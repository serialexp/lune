//! mahina — the C-ABI embedding surface (`libmahina`), doc 59.
//!
//! The ONE file that speaks C ABI (Rule Z-2): a host application (the
//! motivating case: a Rust app via `embed/rust/`) links `libmahina.a` and
//! drives the VM through the `mh_*` exports declared in `include/mahina.h`.
//! The VM core knows nothing about C — the three seams it carries for
//! embedding (`Vm.host_refs`/`parked_results` roots, `function.HostBinding`,
//! the `loaded_chunks` program-image ownership) are generic Zig.
//!
//! The load-bearing contracts (all from doc 59, reviewed):
//!
//! **Rooting (§3.3).** Three `.gc`-walk-only roots cover every way a heap
//! value can be live on the host side: `host_refs` (explicit, generational,
//! long-lived), `parked_results` (every heap value an entry hands out is
//! copied here first), and the callback window (a host fn's `args` live in
//! the caller's rooted registers). The park is cleared only at an **idle-VM**
//! entry (depth 0, no native reentry) that may allocate or run guest code —
//! and such an entry re-parks its own heap-value *arguments* before doing
//! anything that can collect, so "pass a parked value back in" is race-free.
//! Nested entries (from inside a host callback) never clear, so values a
//! callback creates stay rooted until the host's outermost call completes.
//!
//! **Program images (§3.2).** `mh_compile`/`mh_eval` append to
//! `vm.loaded_chunks` — the VM owns every compiled chunk + source copy until
//! `mh_vm_free`, exactly like guest `load()`. Proto ids come from
//! `vm.next_proto_id` so they are VM-unique (the JIT's `guard_func` keys on
//! them). `mh_script_free` frees only the handle.
//!
//! **Protected entries (§3.6).** Every entry that runs guest code captures
//! the VM boundary and, on a catchable fault, renders the located message
//! (while the faulting frames are live) and restores depth/stack/upvalues/
//! region state — the `pcall` recipe — so the VM stays reusable. A
//! non-catchable fault (OOM, replay integrity) marks the VM fatal: further
//! guest-running entries refuse with `MH_ERR_API`.
//!
//! **Values.** `mh_value` is layout-identical to `value.Value` (asserted
//! below) but opaque to the embedder: the public type surface is `mh_type`
//! via `mh_value_type`; internal tag ordinals are not ABI. Tag bytes arriving
//! from C are validated before the value touches the VM; `row_view` never
//! crosses in either direction.
//!
//! Thread discipline: one VM, one thread at a time. Not thread-safe.

const std = @import("std");
const builtin = @import("builtin");
const mahina = @import("mahina");

const interp = mahina.interp;
const function = mahina.function;
const value = mahina.value;
const compiler = mahina.compiler;
const parser = mahina.parser;
const diag = mahina.diag;
const table = mahina.table;
const bytes_obj = mahina.bytes_obj;
const mem = mahina.mem;
const io = mahina.io;
const system = mahina.system;
const pkg_map = mahina.pkg_map;
const host_system = mahina.host_system;
const keyframeser = mahina.keyframeser;
const history = mahina.debug.history;
const hostops = mahina.hostops;
const hostrec = mahina.hostrec;
const hostreplay = mahina.hostreplay;

const Pump = mahina.dap.pump.Pump;
const debug_tcp = @import("debug_tcp.zig");

const Value = mahina.Value;
const Vm = interp.Vm;
const Table = table.Table;
const Proto = mahina.bytecode.Proto;

/// Backing allocator for the exported entry points: malloc, the natural
/// choice for a C library (tests use `createVm` with `std.testing.allocator`
/// instead, so leaks fail the suite).
const c_gpa = std.heap.c_allocator;

/// Doc 60 §3.1: whether this target links the hand-written host-call entry
/// (`src/asm/hostcall_x64.S`). The same predicate gates the file in
/// `build.zig`, so the entry is linked exactly when `mh_call` refers to it.
pub const hostcall_asm = @import("asm/target.zig").hostcallEntry(&builtin.target);

/// The `.S` entry: `mh_call`'s signature, under `mh_call`'s narrow contract
/// (§4.1). Hidden, the reference included (§6.3 checks it per object); only
/// `mh_call` calls it, as a tail call.
const asm_entry = if (hostcall_asm) struct {
    const mahina_hostcall_entry = @extern(
        *const fn (vm: ?*VmBox, callee: mh_value, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: ?*usize) callconv(.c) mh_status,
        .{ .name = "mahina_hostcall_entry", .visibility = .hidden },
    );
} else struct {};

comptime {
    if (hostcall_asm) {
        // The comptime check of the offsets file the entry is assembled with.
        _ = @import("asm/offsets_x64.zig");
        // The three Zig functions the entry calls, hidden: the only
        // default-visibility host-call symbol stays `mh_call` (§4.2). H1,
        // under the name the entry's fallback edge jumps to; the run of an
        // admitted call; and the result-park overflow.
        @export(&hostcallSlow, .{ .name = "mahina_hostcall_slow", .visibility = .hidden });
        @export(&hostcallChain, .{ .name = "mahina_hostcall_chain", .visibility = .hidden });
        @export(&hostcallParkRest, .{ .name = "mahina_hostcall_park_rest", .visibility = .hidden });
    }
}

/// Test builds only: how many calls reached H1 and how many the `.S` entry
/// admitted, so the differential tests can prove which path a call took (a
/// stage-2 diff in which every call fell back would compare H1 with itself).
/// A global, not a `Vm` field: the offsets file needs one `Vm` layout for
/// test and library builds (doc 60 §3.2).
pub var hostcall_counts: if (builtin.is_test) struct { slow: usize = 0, chain: usize = 0 } else void =
    if (builtin.is_test) .{} else {};

/// Root override of `std.debug.SelfInfo`: std's default with JIT code kept out
/// of its unwinder (and the aarch64-windows opt-out); see `src/jit_unwind.zig`.
pub const debug = @import("jit_unwind").debug;

// The static library is linked by a foreign toolchain (cc, rustc), so it must
// supply `__zig_probe_stack` — the x86 stack-probe routine LLVM calls for
// frames larger than a page — itself. It must NOT bundle the rest of Zig's
// compiler-rt: that brings its own memset/memcpy/memmove, which the host's
// linker then resolves for the WHOLE host process instead of libc's (Zig's
// memset is a byte loop — it made the Rust crate's call 47% memset). Weak, so
// another Zig library carrying full compiler-rt in the same host still links.
// Body: lib/compiler_rt/stack_probe.zig of the pinned toolchain.
comptime {
    if (builtin.output_mode == .Lib and builtin.cpu.arch == .x86_64)
        @export(&zigProbeStack, .{ .name = "__zig_probe_stack", .linkage = .weak, .visibility = .hidden });
}

fn zigProbeStack() callconv(.naked) void {
    // %rax = probe length, %rsp = stack pointer. Touch every page between the
    // current and the new stack pointer so a guard page is never skipped.
    asm volatile (
        \\        push   %%rcx
        \\        mov    %%rax, %%rcx
        \\        cmp    $0x1000,%%rcx
        \\        jb     2f
        \\ 1:
        \\        sub    $0x1000,%%rsp
        \\        orl    $0,16(%%rsp)
        \\        sub    $0x1000,%%rcx
        \\        cmp    $0x1000,%%rcx
        \\        ja     1b
        \\ 2:
        \\        sub    %%rcx, %%rsp
        \\        orl    $0,16(%%rsp)
        \\        add    %%rax,%%rsp
        \\        pop    %%rcx
        \\        ret
    );
}

// ---------------------------------------------------------------------------
// public C types (mirrored in include/mahina.h — keep in lockstep)
// ---------------------------------------------------------------------------

pub const mh_status = enum(c_int) {
    ok = 0,
    err_compile = 1,
    err_runtime = 2,
    err_oom = 3,
    err_api = 4,
    /// Doc 65 §7 (Q6): the guest called `os.exit`; not a fault.
    exit = 5,
    /// Doc 73 §7.5: the entry's task waits on the host's operations, and the
    /// host registered no wait callback; not a fault.
    waiting = 6,
    /// Doc 86 §9.4: a debugger client ended the program. The outermost entry
    /// unwound, and the VM is restored and reusable; not a fault.
    terminated = 7,
};

/// The public value *type* — a stable wire enum, deliberately decoupled from
/// the internal `value.Tag` ordinals (which may churn; these must not).
pub const mh_type = enum(c_int) {
    nil = 0,
    boolean = 1,
    int = 2,
    float = 3,
    string = 4,
    table = 5,
    function = 6,
    other = 7,
    bytes = 8,
};

/// Borrowed bytes + length (never NUL-terminated by contract).
pub const mh_str = extern struct {
    ptr: ?[*]const u8 = null,
    len: usize = 0,
};

/// A guest value crossing the boundary. Layout-identical to `value.Value`
/// (asserted below); treat as opaque 16 bytes — construct and inspect only
/// through the `mh_*` value functions.
pub const mh_value = extern struct {
    tag: u8 = 0,
    _pad: [7]u8 = @splat(0),
    payload: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(mh_value) == 16);
    std.debug.assert(@sizeOf(Value) == 16);
    std.debug.assert(@offsetOf(mh_value, "payload") == 8);
    std.debug.assert(@offsetOf(Value, "payload") == 8);
    std.debug.assert(@sizeOf(mh_str) == @sizeOf(usize) * 2);
}

/// VM creation options. Zero-initialized = defaults. `jit`: 0 = default (on),
/// 1 = on, 2 = off — a tri-state so "default" and "explicitly off" are
/// distinguishable (doc 59 §3.7).
pub const mh_config = extern struct {
    jit: c_int = 0,
    /// `MH_SYSTEM_*` groups (`system.Groups` bit order); 0 = none.
    system: c_uint = 0,
    /// Nonzero: failed `io`/`os` calls return `nil, msg, code` instead of
    /// raising (doc 65 §4.4, `Vm.io_errors`).
    lua_io_errors: c_int = 0,
};

pub const mh_mem_stats = extern struct {
    live_bytes: usize = 0,
    peak_bytes: usize = 0,
    total_bytes: usize = 0,
    live_allocations: usize = 0,
};

/// A registered host function (doc 59 §3.5). Multi-result from day one: write
/// up to `max_results` values into `results`, set `*nresults`, return
/// `MH_OK`. Any other status raises a guest error (catchable by `pcall`)
/// carrying the message last set with `mh_error_set`. `max_results` is at most
/// `interp.max_host_results`. `args` and `results` never alias, and nothing
/// else writes `results` while the callback runs (`Vm.callHostNative` hands
/// it a private buffer). The `vm` handle may be used reentrantly (call back into the
/// guest) — but never `mh_vm_free`d from inside the callback.
pub const mh_host_fn = *const fn (
    vm: ?*VmBox,
    userdata: ?*anyopaque,
    args: ?[*]const mh_value,
    nargs: usize,
    results: ?[*]mh_value,
    max_results: usize,
    nresults: *usize,
) callconv(.c) mh_status;

pub const mh_host_fn_destroy = *const fn (userdata: ?*anyopaque) callconv(.c) void;

/// Doc 73 §7.5: the host's wait for its operations, called when every task
/// waits and some wait on the host. It returns once it has settled what it
/// could (`mh_pending_settle`); any status but `MH_OK` raises a guest error
/// carrying the `mh_error_set` message, as a host function's does.
pub const mh_wait_fn = *const fn (vm: ?*VmBox, userdata: ?*anyopaque) callconv(.c) mh_status;

/// Doc 92 §5.5: package map + reader callback for embedding hosts.
pub const mh_pkg_kind = enum(c_int) {
    project = 0,
    registry = 1,
    path = 2,
    _,
};

pub const mh_pkg_dep = extern struct {
    key: mh_str,
    owner: u32,
};

pub const mh_pkg_owner = extern struct {
    kind: mh_pkg_kind,
    key_prefix: mh_str,
    shown_prefix: mh_str,
    deps: ?[*]const mh_pkg_dep = null,
    ndeps: usize = 0,
};

pub const mh_pkg_map = extern struct {
    has_project_root: c_int = 0,
    owners: ?[*]const mh_pkg_owner = null,
    nowners: usize = 0,
};

pub const mh_pkg_read_fn = *const fn (userdata: ?*anyopaque, shown_name: mh_str, out: *mh_str) callconv(.c) c_int;

// ---------------------------------------------------------------------------
// handles
// ---------------------------------------------------------------------------

/// The `mh_vm` handle: the VM plus everything box-level the C surface needs.
/// Field order matters for init (tracking before vm — the allocator handle
/// stores a pointer back into the box, which must be at its final address).
pub const VmBox = struct {
    /// Allocates the box itself + handle boxes + error buffers. The VM's own
    /// memory goes through `tracking` so `mh_mem_stats` sees it.
    backing: std.mem.Allocator,
    tracking: mem.TrackingAllocator,
    vm: Vm,
    /// `print`/`io.write` and `warn` sinks (doc 59 §3.7: nothing escapes to
    /// the process's real stdout/stderr).
    out_sink: io.Writer.Allocating,
    err_sink: io.Writer.Allocating,
    /// Rendered message of the last failing call (`mh_last_error`).
    last_error: std.ArrayList(u8) = .empty,
    /// Message staged by `mh_error_set` for the next failing host callback.
    host_error: std.ArrayList(u8) = .empty,
    /// Why entries are refused, if they are: one byte, so `checkFatal` is
    /// one load.
    block: EntryBlock = .{},
    /// Doc 65 §7: a nested entry (inside a host callback) returned `MH_EXIT`;
    /// when the callback returns, the exit continues outward (`cHostCall`).
    exit_pending: bool = false,
    /// The non-catchable error that set `block.fatal`. A nested entry's goes
    /// on outward when its callback returns, as `exit_pending` does.
    fatal_error: interp.Error = error.OutOfMemory,
    /// Doc 86 §9.4: the `mh_debug` handle attached to this VM, if any.
    debug_handle: ?*DebugHandle = null,
    /// The real OS behind the enabled `mh_config.system` groups (doc 65 §5.2).
    real_sys: host_system.RealSystem = undefined,
    /// Doc 73 §7.5: `mh_set_wait_fn`'s callback; `vm.host_wait` reaches it
    /// through `cWait`.
    wait_fn: ?mh_wait_fn = null,
    wait_userdata: ?*anyopaque = null,
    host_wait: interp.HostWait = undefined,
    /// Doc 92 §5.5: `mh_set_packages`'s reader callback.
    pkg_read_fn: ?mh_pkg_read_fn = null,
    pkg_read_userdata: ?*anyopaque = null,
    /// Doc 86 §9.6: what `mh_register_fn` registered, by id.
    registrations: Registrations = .{},
    /// Doc 86 §9.6: set on a scratch box, the box a replay restores a
    /// keyframe into (`scratchFor`): the live box whose registrations its
    /// host natives are bound to. A scratch box's entries never consult
    /// the session or the live debug handle on the way out.
    live: ?*VmBox = null,
    /// Doc 86 §9.6: a scratch box's object-id index, through which a replay
    /// resolves the values its host records name (`vm.heap.id_index`
    /// points here). Unused by a live box.
    ids: mahina.idindex.IdIndex = undefined,
};

/// What refuses an entry (`checkFatal`).
const EntryBlock = packed struct(u8) {
    /// A non-catchable fault (OOM, replay integrity) poisoned the VM: no
    /// more guest-running entries (doc 59 §3.6).
    fatal: bool = false,
    /// Doc 86 §9.4: a debugger client ended the program, and the outermost
    /// entry has not returned yet. Every entry until then returns
    /// `MH_TERMINATED`, and a callback's return raises it again
    /// (`cHostCall`, `cWait`), whatever the callback returned.
    terminate: bool = false,
    /// Doc 86 §9.4: the debugger is in the host's `wait` or `write`, where
    /// only `mh_debug_feed` and `mh_debug_close` may be called.
    servicing: bool = false,
    /// Doc 86 §9.6: an `MH_FN_PURE` host function is running (`cHostCall`).
    /// Entries of class `.value` may still be called; every other entry
    /// is refused.
    pure: bool = false,
    /// Doc 86 §9.6: a debug session records what the host does to the VM
    /// (`setRecording`). Not a refusal: it sends the entry down its
    /// recorded path (`admit`), which logs the host operations it runs
    /// (`hostops.zig`). In the same byte as the refusals, so an entry's
    /// unrecorded fast path still costs one load and one mask.
    record: bool = false,
    _: u3 = 0,
};

/// What an entry does, for `checkFatal`: whether an `MH_FN_PURE` function
/// may call it (doc 86 §9.6).
const EntryClass = enum {
    /// Reads values, allocates, sets fields and refs, collects: a function
    /// of its arguments and the guest state, which a replay reproduces.
    value,
    /// Runs guest code, or changes box-level state a replay does not
    /// repeat. Refused inside a pure function.
    other,
    /// Never refused (a ref, an iterator step, a raw length): only the
    /// record bit concerns it.
    always,
};

/// The `EntryBlock` bits that refuse an entry of `class`, and, with
/// `record`, the bit that records it.
fn blockMask(comptime class: EntryClass, comptime record: bool) u8 {
    const refuses = class != .always;
    const all: EntryBlock = .{ .fatal = refuses, .terminate = refuses, .servicing = refuses, .pure = class == .other, .record = record };
    return @bitCast(all);
}

/// Doc 86 §9.6: how an entry runs (`admit`).
const Admit = enum {
    /// Unrecorded: the path every entry had before sessions recorded.
    plain,
    /// Its host operations are logged.
    record,
    /// Refused: the caller returns `refuseEntry`'s status.
    refused,

    inline fn mode(comptime self: Admit) hostops.Mode {
        return switch (self) {
            .plain => .plain,
            .record => .record,
            .refused => unreachable,
        };
    }
};

/// Whether an entry made now is recorded: the session asked for it, the
/// VM records, and no pure function is running (a replay calls the pure
/// function again, which repeats what it does).
inline fn recording(box: *const VmBox) bool {
    return box.block.record and !box.block.pure and box.vm.effect_mode == .record;
}

/// `checkFatal` for an entry with a recorded path: one load and one mask
/// when nothing refuses and nothing records.
inline fn admit(box: *VmBox, comptime class: EntryClass) Admit {
    if ((@as(u8, @bitCast(box.block)) & comptime blockMask(class, true)) == 0) return .plain;
    return admitSlow(box, class);
}

noinline fn admitSlow(box: *VmBox, comptime class: EntryClass) Admit {
    if ((@as(u8, @bitCast(box.block)) & comptime blockMask(class, false)) != 0) return .refused;
    return if (recording(box)) .record else .plain;
}

/// Doc 86 §9.6: have the session's VM log what its host does
/// (`hostops.zig`), or stop. The debug session's pump turns it on while it
/// records; tests call it directly.
pub fn setRecording(box: *VmBox, on: bool) void {
    box.block.record = on;
    // Its effect functions and wait are logged too (`callEffectRecorded`,
    // `cWait`), so they are no history barrier.
    box.vm.host_flags.logged = on;
}

/// The `mh_script` handle: a VM-owned program image (see file header). The
/// box is just `{owner, root proto}` — freeing it frees nothing of the image.
pub const ScriptBox = struct {
    owner: *VmBox,
    image: Image,
};

/// A compiled root proto, its index in `loaded_chunks` (what a recorded
/// run names it by, doc 86 §9.6), and whether its code uses tasks (doc 73
/// §7.5).
const Image = struct {
    proto: *const Proto,
    chunk: u32,
    uses_tasks: bool,
};

/// A table iterator (doc 59 §3.4): the deterministic key order materialized
/// ONCE (array part ascending, then hash keys in insertion order — exactly
/// `next`'s order) into a guest table rooted by a host ref, then walked in
/// O(1) per step. Values are read live at each step; keys deleted since
/// `iter_new` are skipped, insertions are not observed.
pub const IterBox = struct {
    owner: *VmBox,
    tbl_ref: u64,
    keys_ref: u64,
    len: usize,
    idx: usize = 0,
};

// ---------------------------------------------------------------------------
// value conversion + validation
// ---------------------------------------------------------------------------

// Conversions are built field by field, never `@bitCast` between the two
// 16-byte structs: a bitcast round-trips through memory as a tag-byte store
// plus a 16-byte reload, which cannot store-forward (see `Value.storeWords`).
// Field-wise, both halves stay in registers — an `mh_value` passed or
// returned by value travels as two 8-byte words.
inline fn toC(v: Value) mh_value {
    std.debug.assert(v.tag != .row_view); // never escapes (doc 59 §3.2)
    return .{ .tag = @intFromEnum(v.tag), .payload = v.payload.bits };
}

/// Write `v` to a C out-pointer as two whole words (`Value.storeWords`), so
/// the host's 8-byte reads of the result forward instead of stalling.
inline fn putC(o: *mh_value, v: Value) void {
    std.debug.assert(v.tag != .row_view); // never escapes (doc 59 §3.2)
    Value.storeWords(@ptrCast(o), v);
}

/// Validate a value arriving from C. Rejects unknown tag bytes, `row_view`
/// (never handed out, so receiving one is API misuse), a null heap pointer,
/// and a boolean whose payload isn't 0 or 1. The VM relies on booleans being
/// canonical: table keys hash and match by raw payload bits (doc 62 §3.5), so
/// a `true` with payload 11 would be a different key from `mh_bool(1)`.
/// Garbage *non-null* heap pointers are undetectable — the usual
/// Lua-C-API-grade unsafety, documented in the header.
fn fromC(cv: mh_value) ?Value {
    const max_tag = @intFromEnum(value.Tag.row_view);
    if (cv.tag >= max_tag) return null; // unknown tags AND row_view
    if (cv.tag == @intFromEnum(value.Tag.heap_ref) and cv.payload == 0) return null;
    if (cv.tag == @intFromEnum(value.Tag.boolean) and cv.payload > 1) return null;
    return .{ .tag = @enumFromInt(cv.tag), .payload = .{ .bits = cv.payload } };
}

fn typeOf(v: Value) mh_type {
    return switch (v.tag) {
        .nil => .nil,
        .boolean => .boolean,
        .int => .int,
        .float => .float,
        .heap_ref => switch (v.heapType()) {
            .string => .string,
            .bytes => .bytes,
            .table, .typed_array => .table,
            .function, .native => .function,
            else => .other,
        },
        .row_view => .other, // unreachable by contract; stay defensive
    };
}

fn strSlice(s: mh_str) ?[]const u8 {
    if (s.len == 0) return "";
    const p = s.ptr orelse return null;
    return p[0..s.len];
}

fn asStr(bytes: []const u8) mh_str {
    return .{ .ptr = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
}

// ---------------------------------------------------------------------------
// box plumbing: errors, parking, protected entries
// ---------------------------------------------------------------------------

fn setLastError(box: *VmBox, msg: []const u8) void {
    box.last_error.clearRetainingCapacity();
    box.last_error.appendSlice(box.backing, msg) catch {};
}

fn setLastErrorFmt(box: *VmBox, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch &buf;
    setLastError(box, msg);
}

/// True when the VM is idle (no guest frames, no native reentry) — the only
/// state in which the parked-results root may be cleared (doc 59 §3.3).
inline fn vmIdle(box: *const VmBox) bool {
    return box.vm.depth == 0 and box.vm.native_reentry_depth == 0;
}

/// Entry prologue for every call that may allocate or run guest code: clear
/// the park iff idle. Callers with heap-value *arguments* must re-park them
/// (`park`) immediately after this, before anything that can collect.
fn parkClearIfIdle(box: *VmBox) void {
    if (vmIdle(box)) hostops.clearPark(&box.vm);
}

/// Root a value in the park. Appending never triggers a collection (the GC
/// runs only at VM allocation sites), so parking freshly-received C arguments
/// is safe even before they are otherwise rooted. The inline slots in the Vm
/// struct take the common 1–3 values of an entry (warm lines — see the
/// `parked_inline` doc comment); the ArrayList is overflow only.
fn park(box: *VmBox, v: Value) mh_status {
    hostops.park(&box.vm, v) catch return oom(box);
    return .ok;
}

fn oom(box: *VmBox) mh_status {
    setLastError(box, "out of memory");
    return .err_oom;
}

/// Doc 86 §9.6: a host operation that failed itself (`hostops.OpError`),
/// as the entry's status. Nothing changed.
noinline fn opFailed(box: *VmBox, e: hostops.OpError) mh_status {
    switch (e) {
        error.OutOfMemory => return oom(box),
        error.EffectLogLimit => {
            setLastError(box, "the debug session's effect log is full");
            return .err_runtime;
        },
        // A replay calls the operations itself, never through an entry.
        error.DebugRewind => {
            setLastError(box, "a replay's rewind reached a host entry");
            return .err_api;
        },
    }
}

/// What a guest-running host operation tells the box of a fault, while the
/// faulting frames are live: `guestFault`'s rendering.
fn faultSink(box: *VmBox) hostops.FaultSink {
    return .{ .ctx = box, .fault = &sinkFault };
}

fn sinkFault(ctx: *anyopaque, vm: *Vm, err: interp.Error) void {
    const box: *VmBox = @ptrCast(@alignCast(ctx));
    std.debug.assert(vm == &box.vm);
    // Not faults: their messages are set when they settle (`settled`).
    if (err == error.Exit or err == error.DebugTerminated) return;
    renderFault(box, err);
}

/// A guest-running host operation's outcome as the entry's status, with
/// what `guestFault` does to the box for each, then `leave`.
fn settled(box: *VmBox, out: hostops.Outcome) mh_status {
    const vm = &box.vm;
    const st: mh_status = switch (out.status) {
        .ok => .ok,
        .raised => .err_runtime,
        .refused => .err_api,
        .exit => blk: {
            setLastErrorFmt(box, "the program called os.exit({d})", .{vm.exit_status});
            // Nested (inside a callback): the exit goes on outward.
            box.exit_pending = !vmIdle(box);
            break :blk .exit;
        },
        .terminated => blk: {
            setLastError(box, "the debugger ended the program");
            box.block.terminate = true;
            break :blk .terminated;
        },
        .fatal => markFatal(box, out.err.?),
        .oom => oom(box),
        .readonly, .compile_error => unreachable,
    };
    return leave(box, st);
}

/// The VM is unusable after `err`, which nothing may catch.
fn markFatal(box: *VmBox, err: interp.Error) mh_status {
    box.block.fatal = true;
    box.fatal_error = err;
    return if (err == error.OutOfMemory) .err_oom else .err_runtime;
}

/// Call `target(args...)` protected, as an entry does: unrecorded through
/// `runProtected` (the caller parked `args`), recorded through
/// `hostops.call`, which parks what it needs itself.
fn callOp(box: *VmBox, comptime mode: hostops.Mode, target: hostops.Target, args: []const Value, results: []Value, nresults: *usize) mh_status {
    const vm = &box.vm;
    if (mode == .plain) {
        const entry_depth = vm.depth;
        const entry_top = vm.stack_top;
        const callee = switch (target) {
            .value => |v| v,
            .task => |f| vm.taskFn(f) catch |e| return leave(box, guestFault(box, entry_depth, entry_top, e)),
        };
        return runProtected(box, callee, args, results, nresults);
    }
    nresults.* = 0;
    const r = hostops.call(vm, mode, target, args, results, faultSink(box)) catch |e| return opFailed(box, e);
    const st = settled(box, r.outcome);
    if (st == .ok) nresults.* = r.produced;
    return st;
}

/// `parkClear` for an entry's mode.
inline fn parkClearOp(box: *VmBox, comptime mode: hostops.Mode) ?mh_status {
    if (mode == .plain) {
        parkClearIfIdle(box);
        return null;
    }
    hostops.parkClear(&box.vm, mode) catch |e| return opFailed(box, e);
    return null;
}

/// `park` for an entry's mode: a recorded entry parks only inside its
/// operations, which a replay repeats, so the park stays the live run's.
inline fn parkOp(box: *VmBox, comptime mode: hostops.Mode, v: Value) mh_status {
    if (mode != .plain) return .ok;
    return park(box, v);
}

/// A host write into a table `table.freeze` froze (doc 76 §5): refused with
/// the guest's message, as Luau's API raises; nothing ran, so nothing unwinds.
fn readonlyRefused(box: *VmBox) mh_status {
    setLastError(box, interp.readonly_message);
    return .err_runtime;
}

/// Handle a fault from guest execution: run the guest code it has left to
/// run (`Vm.escapeHostEntry`: the pending `__close` handlers), render the
/// located message while the faulting frames are live, then restore the
/// boundary (the `pcall` recipe, doc 59 §3.6). A non-catchable fault also
/// marks the VM fatal: it runs nothing more, but its boundary is restored
/// too, so once the outermost entry returns it is idle and can be freed.
fn guestFault(box: *VmBox, entry_depth: u32, entry_top: usize, raised: interp.Error) mh_status {
    const vm = &box.vm;
    const prev_fault = vm.swapUncaughtFault(null);
    defer vm.restoreUncaughtFault(prev_fault);
    const err = vm.escapeHostEntry(entry_depth, raised);
    if (err == error.Exit) {
        // Doc 65 §7 (Q6): `os.exit` ends the program, never the host. The
        // boundary is restored as for a catchable fault, so the VM stays
        // usable; a nested entry leaves the exit pending for its callback's
        // caller. Nested means inside a callback: guest frames below it, or
        // a native the host called directly (`callValue` counts it in
        // `native_reentry_depth`, back to its entry value by now), whose
        // callback's guest call starts at depth 0.
        setLastErrorFmt(box, "the program called os.exit({d})", .{vm.exit_status});
        vm.pending_error = null;
        vm.unwindTo(entry_depth, entry_top);
        box.exit_pending = entry_depth > 0 or vm.native_reentry_depth > 0;
        return .exit;
    }
    if (err == error.GuestCallRefused) {
        // Doc 86 §9.6: a pure function's table get or set reached a
        // metamethod. Refused before any frame was pushed, so there is
        // nothing to unwind past the entry's own boundary.
        renderFault(box, err);
        vm.pending_error = null;
        vm.unwindTo(entry_depth, entry_top);
        return .err_api;
    }
    if (err == error.DebugTerminated) {
        // Doc 86 §9.4: not a fault. The boundary is restored as for a
        // catchable one, and `leave` decides whether this entry is the
        // outermost, which spends the terminate.
        setLastError(box, "the debugger ended the program");
        vm.pending_error = null;
        vm.unwindTo(entry_depth, entry_top);
        box.block.terminate = true;
        return .terminated;
    }
    renderFault(box, err);
    vm.pending_error = null;
    // Doc 61 §4.2: nothing to restore. A capi entry at depth > 0 runs inside
    // a host fn, so the surviving frame was in flight at entry, and an error
    // only ever leaves flags set.
    std.debug.assert(entry_depth == 0 or vm.frames[entry_depth - 1].in_flight);
    vm.unwindTo(entry_depth, entry_top);
    return if (interp.catchable(err)) .err_runtime else markFatal(box, err);
}

/// Render a runtime fault into `last_error`, Lua-style (`chunk:line: msg`)
/// when a location is known. Reads the still-live faulting frames; a failure
/// to allocate the pretty message degrades to the bare error name.
fn renderFault(box: *VmBox, err: interp.Error) void {
    const vm = &box.vm;
    var arena = std.heap.ArenaAllocator.init(box.backing);
    defer arena.deinit();
    const fault = vm.describeFault(err, arena.allocator()) catch {
        setLastError(box, @errorName(err));
        return;
    };
    if (!fault.self_located and fault.line > 0 and fault.frames.len > 0) {
        setLastErrorFmt(box, "{s}:{d}: {s}", .{ fault.chunk, fault.line, fault.message });
    } else {
        setLastError(box, fault.message);
    }
}

/// Doc 63 §5.6: every C API entry moves `host_epoch`, first thing after the
/// box is known, except the exempt ones. Each exempt function says why next
/// to its definition, and `capi_epoch_test.zig` checks it leaves the epoch
/// alone; growing the list needs both.
inline fn bumpEpoch(box: *VmBox) void {
    box.vm.heap.bumpHostEpoch();
}

/// Refuse entry when a prior non-catchable fault poisoned the VM, while the
/// debugger waits on its client, or while a debugger's terminate unwinds to
/// the host's outermost entry (doc 86 §9.4).
/// One load and one mask whatever the class (doc 86 §9.6).
inline fn checkFatal(box: *VmBox, comptime class: EntryClass) ?mh_status {
    if ((@as(u8, @bitCast(box.block)) & comptime blockMask(class, false)) == 0) return null;
    return refuseEntry(box);
}

noinline fn refuseEntry(box: *VmBox) mh_status {
    if (box.block.fatal) {
        setLastError(box, "VM is in a fatal state (prior non-catchable error)");
        return .err_api;
    }
    if (box.block.servicing) {
        setLastError(box, "the debugger is waiting on its client: only mh_debug_feed and mh_debug_close may be called");
        return .err_api;
    }
    if (box.block.pure) return refusePure(box);
    std.debug.assert(box.block.terminate);
    setLastError(box, "the debugger ended the program");
    return .terminated;
}

/// Doc 86 §9.6: an entry an `MH_FN_PURE` function may not call.
noinline fn refusePure(box: *VmBox) mh_status {
    setLastError(box, "not allowed inside an MH_FN_PURE host function");
    return .err_api;
}

/// Doc 86 §9.4: every entry that runs guest code leaves through here, with
/// the status it would return. Without a debug session that is all; the
/// session's work is out of line.
inline fn leave(box: *VmBox, st: mh_status) mh_status {
    if (box.vm.debug == null) return st;
    return leaveDebugged(box, st);
}

/// A terminate the client chose may have set only a flag (at an error stop,
/// say) that no prologue came to read before the entry returned: the entry
/// is ended all the same. The outermost entry, the one that began with the
/// VM idle (`vmIdle` holds again once it has unwound), spends the
/// terminate; a nested one leaves it pending for its callback's caller.
/// The outermost entry also sends the session's pending output, and
/// detaches a session its client left (`Pump.idle`).
noinline fn leaveDebugged(box: *VmBox, st: mh_status) mh_status {
    // A scratch box's VM carries the session's hooks, but a replay's
    // entries end nothing and send nothing (doc 86 §9.6).
    if (box.live != null) return st;
    const hooks = box.vm.debug.?;
    const idle = vmIdle(box);
    if (hooks.terminateRequested()) box.block.terminate = true;
    var out = st;
    if (box.block.terminate) {
        setLastError(box, "the debugger ended the program");
        if (idle) {
            box.block.terminate = false;
            hooks.clearTerminate();
        }
        out = .terminated;
    }
    if (idle) if (box.debug_handle) |h| {
        if (h.detach_pending) {
            box.debug_handle = null;
            freeDebugHandle(h);
        } else h.pump.idle();
    };
    return out;
}

/// `runProtected`'s error path. Doc 86 §9.4: a native the entry called
/// raised `e` out of itself, past no dispatch, so the session hears of it
/// here, before `guestFault` unwinds the frames a stop would show, as the
/// VM's own native boundary reports one (`catchExec`). An error from a
/// closure, or one guest code raised inside the native, was reported where
/// it was raised (`onNativeRaise` tells by `raises`). With no frame of the
/// program's on the stack the session makes no stop.
noinline fn entryFault(box: *VmBox, callee: Value, raises_before: u64, entry_depth: u32, entry_top: usize, e: interp.Error) mh_status {
    const vm = &box.vm;
    if (vm.debug) |d| d.onNativeRaise(vm, callee, raises_before, e, vm.pending_error);
    return leave(box, guestFault(box, entry_depth, entry_top, e));
}

/// Run `callee(args...)` protected, writing into `results` (pre-nil-filled
/// here). On success parks every heap result and returns the produced count
/// via `nresults`. `inline`: two callers, and as a separate function it was
/// a second prologue/epilogue plus argument shuffle on every embedder call.
inline fn runProtected(box: *VmBox, callee: Value, args: []const Value, results: []Value, nresults: *usize) mh_status {
    const vm = &box.vm;
    nresults.* = 0;
    // No defensive nil-fill of `results`: the contract (mahina.h) is that only
    // results[0..*nresults] are defined. `callValue` writes exactly the
    // `produced` prefix it reports, and the fill cost O(max_results) stores on
    // every call (17+ instructions even for a 1-slot buffer).
    const entry_depth = vm.depth;
    const entry_top = vm.stack_top;
    const raises_before = if (vm.debug) |d| d.raises else 0;
    const produced = vm.callValue(callee, args, results) catch |e| return entryFault(box, callee, raises_before, entry_depth, entry_top, e);
    std.debug.assert(vm.pending_error == null);
    for (results[0..produced]) |*r| {
        if (park(box, Value.loadWords(r)) != .ok) return leave(box, .err_oom);
    }
    const st = leave(box, .ok);
    if (st == .ok) nresults.* = produced;
    return st;
}

// ---------------------------------------------------------------------------
// VM lifecycle
// ---------------------------------------------------------------------------

/// Host clock/seed sources — the same ones as the CLI (`main.zig`), portable
/// through `io.zig`; the VM core never sees a syscall.
var host_src_ctx: u8 = 0;

fn hostClockNs(_: *anyopaque) i64 {
    return io.monotonicNs();
}

fn hostRandomSeed(_: *anyopaque) u64 {
    var bytes: [8]u8 = undefined;
    io.hostEntropy(&bytes);
    return std.mem.readInt(u64, &bytes, .little);
}

/// Internal constructor, parameterized on the backing allocator so tests run
/// on `std.testing.allocator` (leak-checked) while the C export uses malloc.
pub fn createVm(backing: std.mem.Allocator, config: mh_config) !*VmBox {
    // Doc 60 §3.2: what comptime can't check about the entry's offsets is a
    // hard stop here, for every VM (the tests' included), never a silent
    // miscompute — the slices' {ptr, len} word order (Q12 (a)), and that the
    // `.S` was assembled with this build's safety-mode offsets block.
    if (hostcall_asm) {
        const offsets = @import("asm/offsets_x64.zig");
        if (!offsets.verifySliceLayout())
            @panic("mahina: slice layout differs from src/asm/offsets_x64.inc (doc 60 Q12)");
        if (!offsets.verifyAssembledMode())
            @panic("mahina: hostcall_x64.S was assembled for the other runtime-safety mode (doc 60 §3.2)");
    }
    if (config.jit < 0 or config.jit > 2) return error.InvalidConfig;
    const box = try backing.create(VmBox);
    errdefer backing.destroy(box);
    box.* = .{
        .backing = backing,
        .tracking = mem.TrackingAllocator.init(backing),
        .vm = undefined,
        .out_sink = undefined,
        .err_sink = undefined,
    };
    // `tracking` is at its final address now — safe to hand out its handle.
    box.vm = try Vm.init(box.tracking.allocator());
    errdefer box.vm.deinit();
    box.out_sink = io.Writer.Allocating.init(box.tracking.allocator());
    box.err_sink = io.Writer.Allocating.init(box.tracking.allocator());
    box.vm.out = &box.out_sink.writer;
    box.vm.err = &box.err_sink.writer;
    // Effects stay `.off` (doc 59 §3.7): plain embedding, no replay. The guest
    // sees the host only through the groups `config.system` enables (doc 65
    // §5.2); with none, it is deterministic: no clock, a fixed random seed.
    const groups = system.Groups.fromMask(config.system);
    box.real_sys = host_system.RealSystem.init(box.tracking.allocator(), io.hostIo(), null);
    errdefer box.real_sys.deinit();
    if (@as(u8, @bitCast(groups)) != 0) box.vm.system = box.real_sys.system();
    if (groups.clock) box.vm.setClockSource(.{ .ctx = &host_src_ctx, .nowNs = &hostClockNs });
    if (groups.random) box.vm.random_seed_source = .{ .ctx = &host_src_ctx, .seed = &hostRandomSeed };
    try box.vm.enableSystem(groups);
    box.vm.io_errors = if (config.lua_io_errors != 0) .lua else .raise;
    if (config.jit != 2) {
        // Default/on: the CLI's production shape (--trace --jit-native).
        box.vm.trace.config.enabled = true;
        box.vm.trace.config.execute = true;
        box.vm.trace.config.optimize = true;
        box.vm.trace.config.native_codegen = true;
    }
    return box;
}

pub fn destroyVm(box: *VmBox) void {
    const backing = box.backing;
    box.vm.deinit();
    // After the VM: its teardown sweep releases the registrations.
    box.registrations.deinit(backing);
    box.real_sys.deinit();
    box.out_sink.deinit();
    box.err_sink.deinit();
    box.last_error.deinit(backing);
    box.host_error.deinit(backing);
    backing.destroy(box);
}

/// Doc 63 §5.6 exempt: creates a VM; no existing VM's state changes.
pub export fn mh_vm_new(config: ?*const mh_config, out: ?**VmBox) mh_status {
    const o = out orelse return .err_api;
    const cfg: mh_config = if (config) |c| c.* else .{};
    o.* = createVm(c_gpa, cfg) catch |e| switch (e) {
        error.OutOfMemory => return .err_oom,
        else => return .err_api,
    };
    return .ok;
}

/// Doc 63 §5.6 exempt: refuses while the VM is executing, so no trace can be
/// suspended across it; otherwise the VM is gone. A VM a fatal error ended
/// is idle once its outermost entry returned (`guestFault`), and is freed
/// like any other. Runs no guest code: nothing left to close is closed.
pub export fn mh_vm_free(vm: ?*VmBox) mh_status {
    const box = vm orelse return .ok;
    // Freeing mid-callback (or with guest frames live) would free the stack
    // under the running guest — a checked API error (doc 59 §3.2).
    if (!vmIdle(box)) {
        setLastError(box, "mh_vm_free while the VM is executing");
        return .err_api;
    }
    if (box.debug_handle != null) {
        setLastError(box, "mh_vm_free while a debugger is attached (mh_debug_detach first)");
        return .err_api;
    }
    destroyVm(box);
    return .ok;
}

// Doc 63 §5.6 exempt (this block, through `mh_mem_stats_get`): they read or
// clear box-side buffers and counters (`last_error`, the output and warning
// sinks, the tracking allocator's stats), never the VM or the GC heap, so
// nothing a trace relies on can change.

pub export fn mh_last_error(vm: ?*VmBox) mh_str {
    const box = vm orelse return .{};
    return asStr(box.last_error.items);
}

/// Exempt as well: reads one plain `Vm` field, no heap.
pub export fn mh_exit_status(vm: ?*VmBox) c_int {
    const box = vm orelse return 0;
    return box.vm.exit_status;
}

// Doc 86 §9.6: inside an `MH_FN_PURE` function the output and warnings
// read as empty and their clears do nothing. A replay's box has its own
// sinks, so what the live box holds is not something a pure function may
// depend on or change.

pub export fn mh_output(vm: ?*VmBox) mh_str {
    const box = vm orelse return .{};
    if (box.block.pure) return .{};
    return asStr(box.out_sink.written());
}

pub export fn mh_output_clear(vm: ?*VmBox) void {
    const box = vm orelse return;
    if (box.block.pure) return;
    box.out_sink.clearRetainingCapacity();
}

pub export fn mh_warnings(vm: ?*VmBox) mh_str {
    const box = vm orelse return .{};
    if (box.block.pure) return .{};
    return asStr(box.err_sink.written());
}

pub export fn mh_warnings_clear(vm: ?*VmBox) void {
    const box = vm orelse return;
    if (box.block.pure) return;
    box.err_sink.clearRetainingCapacity();
}

/// Refused inside an `MH_FN_PURE` function (doc 86 §9.6): the box's
/// allocation counters are not a function of the guest state.
pub export fn mh_mem_stats_get(vm: ?*VmBox, out: ?*mh_mem_stats) mh_status {
    const box = vm orelse return .err_api;
    const o = out orelse return .err_api;
    if (box.block.pure) return refusePure(box);
    o.* = .{
        .live_bytes = box.tracking.stats.live_bytes,
        .peak_bytes = box.tracking.stats.peak_bytes,
        .total_bytes = box.tracking.stats.total_bytes,
        .live_allocations = box.tracking.stats.live_allocations,
    };
    return .ok;
}

/// Force a full GC cycle. Non-clearing (parked results are roots and must
/// survive an explicit collect — that is the park's whole purpose).
pub export fn mh_collect(vm: ?*VmBox) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    switch (admit(box, .value)) {
        .refused => return refuseEntry(box),
        .plain => box.vm.collect(),
        .record => hostops.collect(&box.vm, .record) catch |e| return opFailed(box, e),
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// compile / run / eval
// ---------------------------------------------------------------------------

/// Parse + compile into a VM-owned program image (`hostops.compile`). Null
/// when it does not compile, with the diagnostics rendered into
/// `last_error`.
fn compileImage(box: *VmBox, comptime mode: hostops.Mode, src: []const u8, name: []const u8) error{OutOfMemory}!?Image {
    const vm = &box.vm;
    var diags = diag.Diagnostics.init(vm.gpa);
    defer diags.deinit();
    const c = try hostops.compile(vm, mode, src, name, &diags) orelse {
        setErrorFromDiags(box, &diags);
        return null;
    };
    return .{ .proto = vm.loaded_chunks.items[c.index].chunk.proto, .chunk = c.index, .uses_tasks = c.uses_tasks };
}

/// `mh_compile` and `mh_eval`'s compile, after the park clear.
fn compileEntry(box: *VmBox, comptime mode: hostops.Mode, src: []const u8, name: []const u8) union(enum) { image: Image, status: mh_status } {
    const image = compileImage(box, mode, src, if (name.len > 0) name else "chunk") catch return .{ .status = oom(box) };
    return if (image) |img| .{ .image = img } else .{ .status = .err_compile };
}

fn setErrorFromDiags(box: *VmBox, diags: *const diag.Diagnostics) void {
    box.last_error.clearRetainingCapacity();
    for (diags.list.items) |d| {
        var buf: [512]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{d}: {s}: {s}\n", .{ d.line, @tagName(d.severity), d.message }) catch continue;
        box.last_error.appendSlice(box.backing, line) catch return;
    }
    if (box.last_error.items.len == 0) setLastError(box, "compile error");
}

/// Run a root proto: fresh closure + protected call. The closure is rooted
/// by the frame the instant `callValue` pushes it; between `newClosure` and
/// that push nothing allocates (straight-line), so no collect window exists.
///
/// Doc 73 §7.5: a chunk whose code uses tasks runs as one when the host has
/// no wait callback, so its awaits can hand `MH_WAITING` back. Either way
/// the ready tasks then run, as the CLI's drain runs them; tasks still
/// waiting on the host stay for `mh_tasks_run`.
fn runImage(box: *VmBox, comptime mode: hostops.Mode, img: Image, results: []Value, nresults: *usize) mh_status {
    nresults.* = 0;
    const f = hostops.closure(&box.vm, mode, img.chunk) catch return oom(box);
    if (img.uses_tasks and box.vm.host_wait == null) return runTask(box, mode, .enter, f, &.{}, results, nresults);
    const st = callOp(box, mode, .{ .value = f }, &.{}, results, nresults);
    if (box.vm.task_lib == null or st != .ok) return st;
    var n: usize = 0;
    const ts = callOp(box, mode, .{ .task = .tick }, &.{}, &.{}, &n);
    if (ts != .ok) nresults.* = 0;
    return ts;
}

/// Room for a task entry's arguments or results plus one: on the stack
/// when they fit, else on the box's allocator.
const TaskBuf = struct {
    inline_buf: [16]Value = undefined,
    heap: []Value = &.{},

    fn get(self: *TaskBuf, box: *VmBox, n: usize) ?[]Value {
        if (n <= self.inline_buf.len) return self.inline_buf[0..n];
        self.heap = box.backing.alloc(Value, n) catch return null;
        return self.heap;
    }

    fn deinit(self: *TaskBuf, box: *VmBox) void {
        box.backing.free(self.heap);
    }
};

/// Doc 73 §7.5: call the task library's `which` (`call`, `enter` or
/// `result`) with `lead` and `args`, and hand back what it gives as an
/// entry's outcome: `MH_OK` and the task's results, `MH_WAITING` and the
/// task (in `results[0]`) while it waits, `MH_ERR_API` for no task. The
/// caller has rooted `lead` and `args`.
fn runTask(box: *VmBox, comptime mode: hostops.Mode, which: Vm.TaskFn, lead: Value, args: []const Value, results: []Value, nresults: *usize) mh_status {
    nresults.* = 0;
    if (parkOp(box, mode, lead) != .ok) return .err_oom;
    var in_buf: TaskBuf = .{};
    defer in_buf.deinit(box);
    var out_buf: TaskBuf = .{};
    defer out_buf.deinit(box);
    const in = in_buf.get(box, args.len + 1) orelse return oom(box);
    const out = out_buf.get(box, results.len + 1) orelse return oom(box);
    in[0] = lead;
    @memcpy(in[1..], args);
    var got: usize = 0;
    const st = callOp(box, mode, .{ .task = which }, in, out, &got);
    if (st != .ok) return st;
    if (got == 0 or out[0].tag != .boolean) {
        setLastError(box, "not a task");
        return .err_api;
    }
    const n = @min(got - 1, results.len);
    for (results[0..n], out[1 .. n + 1]) |*r, v| Value.storeWords(r, v);
    nresults.* = n;
    return if (out[0].payload.bits != 0) .ok else .waiting;
}

pub export fn mh_compile(vm: ?*VmBox, src: mh_str, name: mh_str, out: ?**ScriptBox) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const o = out orelse return .err_api;
    const a = admit(box, .other);
    if (a == .refused) return refuseEntry(box);
    const src_bytes = strSlice(src) orelse return badStr(box);
    const name_bytes = strSlice(name) orelse return badStr(box);
    const image = switch (a) {
        .refused => unreachable,
        inline else => |m| img: {
            if (parkClearOp(box, comptime m.mode())) |s| return s;
            switch (compileEntry(box, comptime m.mode(), src_bytes, name_bytes)) {
                .image => |img| break :img img,
                .status => |s| return s,
            }
        },
    };
    const sb = box.backing.create(ScriptBox) catch return oom(box);
    sb.* = .{ .owner = box, .image = image };
    o.* = sb;
    return .ok;
}

/// Doc 63 §5.6 exempt: frees only the box-side handle; the program image
/// stays VM-owned (`compileImage`), so no VM state changes.
pub export fn mh_script_free(script: ?*ScriptBox) void {
    const sb = script orelse return;
    sb.owner.backing.destroy(sb);
}

pub export fn mh_run(vm: ?*VmBox, script: ?*ScriptBox, results: ?[*]mh_value, max_results: usize, nresults: ?*usize) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const sb = script orelse return .err_api;
    const nres = nresults orelse return .err_api;
    nres.* = 0;
    const a = admit(box, .other);
    if (a == .refused) return refuseEntry(box);
    if (sb.owner != box) {
        setLastError(box, "script belongs to a different VM");
        return .err_api;
    }
    switch (a) {
        .refused => unreachable,
        inline else => |m| {
            if (parkClearOp(box, comptime m.mode())) |s| return s;
            return runImage(box, comptime m.mode(), sb.image, resultsSlice(results, max_results), nres);
        },
    }
}

/// Doc 83 §8.3: the source formatter, no VM needed. `.ok` with the formatted
/// text in `out`; `.err_compile` with the diagnostics (one `line N: error: msg`
/// per line) in `errors` when the source has syntax errors or a comment the
/// formatter will not move. Both strings are library-allocated: release each
/// with `mh_str_free`.
pub export fn mh_format(src: mh_str, out: ?*mh_str, errors: ?*mh_str) mh_status {
    const o = out orelse return .err_api;
    const e = errors orelse return .err_api;
    o.* = .{};
    e.* = .{};
    const bytes = strSlice(src) orelse return .err_api;
    var diags = mahina.diag.Diagnostics.init(c_gpa);
    defer diags.deinit();
    const text = mahina.format.format(c_gpa, bytes, &diags) catch |err| switch (err) {
        error.OutOfMemory => return .err_oom,
        error.SyntaxError => {
            var msg: std.ArrayList(u8) = .empty;
            for (diags.list.items) |d| {
                msg.print(c_gpa, "line {d}: {s}: {s}\n", .{ d.line, @tagName(d.severity), d.message }) catch {
                    msg.deinit(c_gpa);
                    return .err_oom;
                };
            }
            const owned = msg.toOwnedSlice(c_gpa) catch {
                msg.deinit(c_gpa);
                return .err_oom;
            };
            e.* = asStr(owned);
            return .err_compile;
        },
        error.UnplacedComment => {
            const owned = c_gpa.dupe(u8, "a comment sits where the formatter cannot place it\n") catch return .err_oom;
            e.* = asStr(owned);
            return .err_compile;
        },
    };
    o.* = asStr(text);
    return .ok;
}

/// Release a string `mh_format` returned. An empty one is a no-op.
pub export fn mh_str_free(s: mh_str) void {
    const p = s.ptr orelse return;
    if (s.len == 0) return;
    c_gpa.free(@constCast(p)[0..s.len]);
}

pub export fn mh_eval(vm: ?*VmBox, src: mh_str, name: mh_str, results: ?[*]mh_value, max_results: usize, nresults: ?*usize) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const nres = nresults orelse return .err_api;
    nres.* = 0;
    const a = admit(box, .other);
    if (a == .refused) return refuseEntry(box);
    const src_bytes = strSlice(src) orelse return badStr(box);
    const name_bytes = strSlice(name) orelse return badStr(box);
    switch (a) {
        .refused => unreachable,
        inline else => |m| {
            if (parkClearOp(box, comptime m.mode())) |s| return s;
            const image = switch (compileEntry(box, comptime m.mode(), src_bytes, name_bytes)) {
                .image => |img| img,
                .status => |s| return s,
            };
            return runImage(box, comptime m.mode(), image, resultsSlice(results, max_results), nres);
        },
    }
}

fn badStr(box: *VmBox) mh_status {
    setLastError(box, "invalid mh_str (null ptr with non-zero len)");
    return .err_api;
}

/// Reinterpret the C results buffer as `[]Value` (layout-identical).
fn resultsSlice(results: ?[*]mh_value, max: usize) []Value {
    if (max == 0) return &.{};
    const p = results orelse return &.{};
    const vp: [*]Value = @ptrCast(p);
    return vp[0..max];
}

// ---------------------------------------------------------------------------
// call-in
// ---------------------------------------------------------------------------

/// Doc 60 §4.1 layer 1: the public checks, then a tail call into the entry
/// with the identical signature — H1 (`hostcallSlow`) today; on targets
/// with a hand-written entry (H3) that entry, which falls back to H1 itself.
/// `always_tail` is deliberate: if the toolchain cannot tail-call this
/// seven-parameter C-ABI shape it is a compile error, never a silent extra
/// frame (doc 60 Q11).
pub export fn mh_call(vm: ?*VmBox, callee: mh_value, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: ?*usize) mh_status {
    const box = vm orelse return .err_api;
    // Also covers the hand-written entry (doc 60), which this tail-calls.
    bumpEpoch(box);
    box.vm.pkg_map_locked = true;
    const nres = nresults orelse return .err_api;
    nres.* = 0;
    // A null buffer already meant "no results" (`resultsSlice`); normalizing
    // here means no inner layer sees a null `results` with a nonzero length.
    const max = if (results == null) 0 else max_results;
    switch (admit(box, .other)) {
        .plain => {},
        .refused => return refuseEntry(box),
        .record => return hostcallRecorded(box, callee, args, nargs, results, max, nres),
    }
    // Doc 73 §7.5: once the VM has the task library, a call may run as a task.
    if (box.vm.task_lib != null)
        return @call(.always_tail, hostcallTasks, .{ box, callee, args, nargs, results, max, nres });
    if (hostcall_asm)
        return @call(.always_tail, asm_entry.mahina_hostcall_entry, .{ box, callee, args, nargs, results, max, nres });
    return @call(.always_tail, hostcallSlow, .{ box, callee, args, nargs, results, max, nres });
}

/// Doc 73 §7.5: `mh_call` in a VM that loaded the task library. Without a
/// wait callback the call runs as a task, so an await in it can hand
/// `MH_WAITING` back; with one, an await waits there, and the call is H1's.
/// `mh_call`'s narrow contract, as `hostcallSlow`'s.
fn hostcallTasks(vm: ?*VmBox, callee: mh_value, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: ?*usize) callconv(.c) mh_status {
    const box = vm.?;
    if (box.vm.host_wait != null) return hostcallSlow(vm, callee, args, nargs, results, max_results, nresults);
    const cv = fromC(callee) orelse return badValue(box);
    const cargs = argsSlice(box, args, nargs) orelse return badValue(box);
    parkClearIfIdle(box);
    if (park(box, cv) != .ok) return .err_oom;
    for (cargs) |*a| if (park(box, Value.loadWords(a)) != .ok) return .err_oom;
    return runTask(box, .plain, .call, cv, cargs, resultsSlice(results, max_results), nresults.?);
}

/// Doc 86 §9.6: `mh_call` while the session records. Every call goes
/// through `hostops.call`, which logs it and runs an outermost closure call
/// as a host entry a keyframe can be taken inside; a VM with the task
/// library runs it as a task, as `hostcallTasks` does.
noinline fn hostcallRecorded(box: *VmBox, callee: mh_value, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nres: *usize) mh_status {
    const cv = fromC(callee) orelse return badValue(box);
    const cargs = argsSlice(box, args, nargs) orelse return badValue(box);
    if (parkClearOp(box, .record)) |s| return s;
    const out = resultsSlice(results, max_results);
    if (box.vm.task_lib != null and box.vm.host_wait == null) return runTask(box, .record, .call, cv, cargs, out, nres);
    return callOp(box, .record, .{ .value = cv }, cargs, out, nres);
}

/// Doc 60 §6.1, for the differential tests: `mh_call` with H1 as its target
/// on every target — stage 1's leg under test, and stage 2's reference for
/// the `.S` entry. The public checks are `mh_call`'s, line for line; keep
/// the two in step. Not exported and not called by the library.
pub fn mhCallViaH1(vm: ?*VmBox, callee: mh_value, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: ?*usize) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const nres = nresults orelse return .err_api;
    nres.* = 0;
    if (checkFatal(box, .other)) |s| return s;
    const max = if (results == null) 0 else max_results;
    if (box.vm.task_lib != null) return hostcallTasks(box, callee, args, nargs, results, max, nres);
    return hostcallSlow(box, callee, args, nargs, results, max, nres);
}

/// Doc 60 H1: the minimal-work host call, in Zig — the reference entry, the
/// fallback for every pre-commit rejection of a hand-written entry, and the
/// whole path on targets without one. Narrow contract (established by
/// `mh_call`): `vm`/`nresults` non-null, VM not fatal, `*nresults == 0`,
/// `results` non-null whenever `max_results > 0`. Closure callees take the
/// dedicated push + `runPushedFrame` path; natives, `__call` targets and
/// type errors keep going through `callValue` (`runProtected`) unchanged.
fn hostcallSlow(vm: ?*VmBox, callee: mh_value, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: ?*usize) callconv(.c) mh_status {
    const box = vm.?;
    const nres = nresults.?;
    if (builtin.is_test) hostcall_counts.slow += 1;
    // Doc 60 §5.4 check site 3: every H1 entry, whatever routed it here.
    if (std.debug.runtime_safety) std.debug.assert(box.vm.trace.fast_block == box.vm.fastBlockReference());
    std.debug.assert(nres.* == 0 and !box.block.fatal and (max_results == 0 or results != null));
    const cv = fromC(callee) orelse return badValue(box);
    const cargs = argsSlice(box, args, nargs) orelse return badValue(box);
    // Doc 59 §3.3: clear-then-re-park — the incoming values may live only in
    // the (just-cleared) park, so root them again before anything collects.
    parkClearIfIdle(box);
    if (park(box, cv) != .ok) return .err_oom;
    for (cargs) |*a| if (park(box, Value.loadWords(a)) != .ok) return .err_oom;
    const out = resultsSlice(results, max_results);
    if (cv.isHeap() and cv.heapType() == .function)
        return callClosure(box, function.Closure.fromHeader(cv.asHeap()), cargs, out, nres);
    return runProtected(box, cv, cargs, out, nres);
}

/// Doc 60 H1 closure path: `callValue`'s closure arm without its generic
/// dispatch, wrapped like `runProtected` — push, run, copy out, restore,
/// park results. The observable contract (results, parks, errors, VM state)
/// is `runProtected`'s; the stage-1 differential tests hold it to that.
inline fn callClosure(box: *VmBox, cl: *const function.Closure, args: []const Value, results: []Value, nres: *usize) mh_status {
    const vm = &box.vm;
    const entry_depth = vm.depth;
    const entry_top = vm.stack_top;
    const base = vm.pushHostCall(cl, args) catch |e| return leave(box, guestFault(box, entry_depth, entry_top, e));
    const fr = vm.runPushedFrame(entry_depth, base) catch |e| return leave(box, guestFault(box, entry_depth, entry_top, e));
    std.debug.assert(vm.pending_error == null);
    // The boundary frame is popped but `stack_top` still covers its window,
    // so the result registers are live and rooted: copy out, then shrink.
    const produced = @min(@as(usize, fr.count), results.len);
    // One pass: copy each result out and park it. Parking never collects
    // (`park`), so the registers stay intact for the rest of the walk. The
    // parks land in the same order as `runProtected`'s copy-then-park, and
    // on OOM `*nresults` stays 0, so the copied prefix is undefined either
    // way (mahina.h). The window is taken once; through `vm` every result
    // store may alias the lane bases (doc 60 §5.6).
    const w = vm.frameWindow(base + fr.reg, produced);
    var status: mh_status = .ok;
    for (results[0..produced], 0..) |*r, k| {
        const v = w.get(k);
        // Whole-word stores: the C side reads `results` as 8-byte words.
        Value.storeWords(r, v);
        if (park(box, v) != .ok) {
            status = .err_oom;
            break;
        }
    }
    vm.stack_top = entry_top;
    status = leave(box, status);
    if (status != .ok) return status;
    nres.* = produced;
    return .ok;
}

/// Doc 60 §4.2: what `mahina_hostcall_chain` returns to the `.S` entry in
/// `rax`/`rdx`. `status` comes first, so it is already in `eax`; on `MH_OK`
/// `frame_result` (`rdx`) is the packed `FrameResult`. Both offsets and the
/// size are in the offsets file.
pub const ChainResult = extern struct { status: u64, frame_result: u64 };

/// Doc 60 §4.1 layer 3: run the frame the `.S` entry just pushed at
/// `frames[entry_depth]` (callee window at `base`). On an error, the fault
/// contract runs here, unchanged (§4.3 step 14), while the faulting frames
/// are live; the entry then only restores its registers and returns.
fn hostcallChain(box: *VmBox, base: usize, entry_top: usize, entry_depth: u32) callconv(.c) ChainResult {
    const vm = &box.vm;
    if (builtin.is_test) hostcall_counts.chain += 1;
    std.debug.assert(!vm.reg_top_pending);
    const fr = vm.runPushedFrame(entry_depth, base) catch |e|
        return .{ .status = @intCast(@intFromEnum(leave(box, guestFault(box, entry_depth, entry_top, e)))), .frame_result = 0 };
    std.debug.assert(vm.pending_error == null);
    return .{ .status = @intFromEnum(mh_status.ok), .frame_result = @bitCast(fr) };
}

/// Doc 60 §4.3 step 10: park the heap values among `results[from..produced]`
/// once the `.S` entry has run out of inline slots — through the ordinary
/// `park` (inline, then the overflow list), so the order and the OOM
/// behaviour are `callClosure`'s. The entry has already copied every result
/// out and restored `stack_top`; `*nresults` stays 0 on an error.
fn hostcallParkRest(box: *VmBox, results: ?[*]const mh_value, from: usize, produced: usize) callconv(.c) mh_status {
    const rs: [*]const Value = @ptrCast(results.?);
    for (rs[from..produced]) |*r| {
        if (park(box, Value.loadWords(r)) != .ok) return .err_oom;
    }
    return .ok;
}

/// Doc 60 §6.1 stage 1: the pre-H1 `mh_call`, kept verbatim as the
/// differential tests' reference leg (`mh_call` → `callValue` for every
/// callee). Not exported and not called by the library.
pub fn hostcallReference(vm: ?*VmBox, callee: mh_value, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: ?*usize) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box); // the boundary bump `mh_call` carries (doc 63 §5.6)
    const nres = nresults orelse return .err_api;
    nres.* = 0;
    if (checkFatal(box, .other)) |s| return s;
    const cv = fromC(callee) orelse return badValue(box);
    const cargs = argsSlice(box, args, nargs) orelse return badValue(box);
    // Doc 59 §3.3: clear-then-re-park — the incoming values may live only in
    // the (just-cleared) park, so root them again before anything collects.
    parkClearIfIdle(box);
    if (park(box, cv) != .ok) return .err_oom;
    for (cargs) |*a| if (park(box, Value.loadWords(a)) != .ok) return .err_oom;
    return runProtected(box, cv, cargs, resultsSlice(results, max_results), nres);
}

/// Validate + reinterpret the C args buffer as `[]const Value`.
fn argsSlice(box: *VmBox, args: ?[*]const mh_value, nargs: usize) ?[]const Value {
    _ = box;
    if (nargs == 0) return &.{};
    const p = args orelse return null;
    // Validate through the two words only — copying each `mh_value` whole
    // drags its padding through odd-sized stack moves that stall the reload.
    for (p[0..nargs]) |*cv| {
        if (fromC(.{ .tag = cv.tag, .payload = cv.payload }) == null) return null;
    }
    const vp: [*]const Value = @ptrCast(p);
    return vp[0..nargs];
}

fn badValue(box: *VmBox) mh_status {
    setLastError(box, "invalid mh_value (bad tag, null heap pointer or non-0/1 boolean)");
    return .err_api;
}

// ---------------------------------------------------------------------------
// tasks and the host's operations (doc 73 §7.5)
// ---------------------------------------------------------------------------

/// `Vm.host_wait` for a registered `mh_wait_fn`: a failing status raises
/// as a host function's does (`cHostCall`).
///
/// Doc 86 §9.6: while the session records, the call and what it ended with
/// are logged (`host_call`, `host_return`), and what the host does inside
/// it is logged between them.
fn cWait(ctx: *anyopaque, vm: *Vm) anyerror!void {
    const box: *VmBox = @ptrCast(@alignCast(ctx));
    std.debug.assert(vm == &box.vm);
    const rec = box.live == null and recording(box);
    if (rec) try hostops.hostCall(vm, hostrec.wait_registration, &.{});
    const st = box.wait_fn.?(box, box.wait_userdata);
    const r: HostResult = if (box.exit_pending)
        .{ .outcome = .exit }
    else if (box.block.terminate)
        .{ .outcome = .terminated }
    else if (box.block.fatal)
        .{ .outcome = .fatal }
    else if (st != .ok)
        .{ .outcome = .failed }
    else
        .{ .outcome = .ok };
    if (rec) hostops.hostReturn(vm, r.outcome, &.{}, hostMessage(box, r, "host wait error"));
    _ = try hostResult(box, r, "host wait error");
}

/// Register (or, with a null `wait_fn`, clear) the host's wait. With one,
/// an await with nothing ready calls it, and entries don't run as tasks.
pub export fn mh_set_wait_fn(vm: ?*VmBox, wait_fn: ?mh_wait_fn, userdata: ?*anyopaque) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    // Doc 86 §9.6: box-level state a replay does not repeat.
    if (box.block.pure) return refusePure(box);
    const hw: ?*interp.HostWait = if (wait_fn != null) &box.host_wait else null;
    if (recording(box)) hostops.setWait(&box.vm, .record, hw) catch |e| return opFailed(box, e);
    box.wait_fn = wait_fn;
    box.wait_userdata = userdata;
    box.host_wait = .{ .ctx = box, .wait = &cWait };
    box.vm.host_wait = hw;
    return .ok;
}

fn cPkgRead(ctx: *anyopaque, _: pkg_map.OwnerId, shown_name: []const u8, _: []const u8) pkg_map.ReadResult {
    const box: *VmBox = @ptrCast(@alignCast(ctx));
    const read_fn = box.pkg_read_fn orelse return .not_found;
    box.host_error.clearRetainingCapacity();
    var out: mh_str = .{};
    const status = read_fn(box.pkg_read_userdata, .{
        .ptr = if (shown_name.len == 0) null else shown_name.ptr,
        .len = shown_name.len,
    }, &out);
    if (status < 0) {
        const msg = if (box.host_error.items.len > 0) box.host_error.items else "package reader error";
        return .{ .err = msg };
    }
    if (status == 0) return .not_found;
    return if (strSlice(out)) |s| .{ .found = s } else .not_found;
}

/// Doc 92 §5.5: install the VM's package map and host-supplied package file
/// reader. May be called at most once before any guest code runs or recording
/// starts, and cannot be cleared or replaced afterwards (except once on a
/// keyframe-restored VM with an equal map to attach a reader).
pub export fn mh_set_packages(
    vm: ?*VmBox,
    map: ?*const mh_pkg_map,
    read_fn: ?mh_pkg_read_fn,
    userdata: ?*anyopaque,
) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    if (box.block.pure) return refusePure(box);
    if (recording(box)) {
        setLastError(box, "mh_set_packages: cannot set package map while recording");
        return .err_api;
    }

    const m = map orelse {
        setLastError(box, "mh_set_packages: map must not be null (package maps cannot be cleared)");
        return .err_api;
    };

    var arena = std.heap.ArenaAllocator.init(box.backing);
    defer arena.deinit();
    const a = arena.allocator();

    if (m.nowners > 0 and m.owners == null) {
        setLastError(box, "mh_set_packages: owners pointer is null with nowners > 0");
        return .err_api;
    }

    const owners = a.alloc(pkg_map.Owner, m.nowners) catch return oom(box);
    const raw_owners = if (m.owners) |p| p[0..m.nowners] else &[_]mh_pkg_owner{};
    for (raw_owners, 0..) |ro, i| {
        const kind: pkg_map.PackageKind = switch (ro.kind) {
            .project => .project,
            .registry => .registry,
            .path => .path,
            _ => {
                setLastError(box, "mh_set_packages: invalid package kind");
                return .err_api;
            },
        };
        const key_prefix = strSlice(ro.key_prefix) orelse {
            setLastError(box, "mh_set_packages: invalid key_prefix string");
            return .err_api;
        };
        const shown_prefix = strSlice(ro.shown_prefix) orelse {
            setLastError(box, "mh_set_packages: invalid shown_prefix string");
            return .err_api;
        };
        if (ro.ndeps > 0 and ro.deps == null) {
            setLastError(box, "mh_set_packages: deps pointer is null with ndeps > 0");
            return .err_api;
        }
        const deps = a.alloc(pkg_map.DepEdge, ro.ndeps) catch return oom(box);
        const raw_deps = if (ro.deps) |p| p[0..ro.ndeps] else &[_]mh_pkg_dep{};
        for (raw_deps, 0..) |rd, j| {
            const key = strSlice(rd.key) orelse {
                setLastError(box, "mh_set_packages: invalid dependency key string");
                return .err_api;
            };
            deps[j] = .{ .key = key, .owner = rd.owner };
        }
        owners[i] = .{
            .kind = kind,
            .key_prefix = key_prefix,
            .shown_prefix = shown_prefix,
            .deps = deps,
        };
    }

    const pm: pkg_map.PackageMap = .{
        .has_project_root = m.has_project_root != 0,
        .owners = owners,
    };
    const reader: ?pkg_map.PackageReader = if (read_fn != null) .{
        .ctx = box,
        .read = &cPkgRead,
    } else null;

    box.vm.setPackageMap(pm, reader) catch |e| switch (e) {
        error.OutOfMemory => return oom(box),
        error.PackageMapAlreadySet => {
            setLastError(box, "mh_set_packages: package map is already set and cannot be replaced");
            return .err_api;
        },
        error.PackageMapLocked => {
            setLastError(box, "mh_set_packages: cannot set package map after guest code has run or recording has started");
            return .err_api;
        },
        error.PackageMapMismatch => {
            setLastError(box, "mh_set_packages: package map does not match the VM's restored package map");
            return .err_api;
        },
        else => {
            setLastErrorFmt(box, "mh_set_packages: invalid package map: {s}", .{@errorName(e)});
            return .err_api;
        },
    };
    box.pkg_read_fn = read_fn;
    box.pkg_read_userdata = userdata;
    return .ok;
}

/// A new host operation in flight: a value the guest can await, finished
/// by `mh_pending_settle`. Loads the task library if the VM hasn't yet.
pub export fn mh_pending_new(vm: ?*VmBox, out: ?*mh_value) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const o = out orelse return .err_api;
    var r: [1]Value = undefined;
    var n: usize = 0;
    const st = switch (admit(box, .other)) {
        .refused => return refuseEntry(box),
        inline else => |m| st: {
            if (parkClearOp(box, comptime m.mode())) |s| return s;
            break :st callOp(box, comptime m.mode(), .{ .task = .pending }, &.{}, &r, &n);
        },
    };
    if (st != .ok) return st;
    std.debug.assert(n == 1);
    putC(o, r[0]);
    return .ok;
}

/// Finish the operation `op`: with `ok`, its awaits give `values`;
/// without, they raise `values[0]` (nil if `n` is 0). The tasks waiting on
/// it become ready; they run in the wait callback's caller, or at the next
/// `mh_tasks_run`.
pub export fn mh_pending_settle(vm: ?*VmBox, op: mh_value, ok: c_int, values: ?[*]const mh_value, n: usize) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const a = admit(box, .other);
    if (a == .refused) return refuseEntry(box);
    const ov = fromC(op) orelse return badValue(box);
    const vals = argsSlice(box, values, n) orelse return badValue(box);
    switch (a) {
        .refused => unreachable,
        inline else => |m| return pendingSettle(box, comptime m.mode(), ov, ok != 0, vals),
    }
}

fn pendingSettle(box: *VmBox, comptime mode: hostops.Mode, ov: Value, ok: bool, vals: []const Value) mh_status {
    if (parkClearOp(box, mode)) |s| return s;
    if (parkOp(box, mode, ov) != .ok) return .err_oom;
    for (vals) |*a| if (parkOp(box, mode, Value.loadWords(a)) != .ok) return .err_oom;
    var in_buf: TaskBuf = .{};
    defer in_buf.deinit(box);
    const in = in_buf.get(box, vals.len + 2) orelse return oom(box);
    in[0] = ov;
    in[1] = Value.boolean(ok);
    @memcpy(in[2..], vals);
    var none: usize = 0;
    return callOp(box, mode, .{ .task = .settle }, in, &.{}, &none);
}

/// Run the ready tasks, waiting on the host (with a wait callback) while
/// its operations are in flight: `MH_OK` once nothing is left to run,
/// `MH_WAITING` while tasks wait on operations and there is no callback.
pub export fn mh_tasks_run(vm: ?*VmBox) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const a = admit(box, .other);
    if (a == .refused) return refuseEntry(box);
    if (box.vm.task_lib == null) return .ok;
    var r: [1]Value = undefined;
    var n: usize = 0;
    const st = switch (a) {
        .refused => unreachable,
        inline else => |m| st: {
            if (parkClearOp(box, comptime m.mode())) |s| return s;
            break :st callOp(box, comptime m.mode(), .{ .task = .tick }, &.{}, &r, &n);
        },
    };
    if (st != .ok) return st;
    std.debug.assert(n == 1 and r[0].tag == .boolean);
    return if (r[0].payload.bits != 0) .ok else .waiting;
}

/// The outcome of a task an entry handed back with `MH_WAITING`: `MH_OK`
/// and its results once it is done, `MH_WAITING` (and the task) while it
/// waits, `MH_ERR_RUNTIME` with its error once it failed.
pub export fn mh_task_result(vm: ?*VmBox, task: mh_value, results: ?[*]mh_value, max_results: usize, nresults: ?*usize) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const nres = nresults orelse return .err_api;
    nres.* = 0;
    const a = admit(box, .other);
    if (a == .refused) return refuseEntry(box);
    const tv = fromC(task) orelse return badValue(box);
    if (box.vm.task_lib == null) {
        setLastError(box, "not a task");
        return .err_api;
    }
    switch (a) {
        .refused => unreachable,
        inline else => |m| {
            if (parkClearOp(box, comptime m.mode())) |s| return s;
            return runTask(box, comptime m.mode(), .result, tv, &.{}, resultsSlice(results, max_results), nres);
        },
    }
}

// ---------------------------------------------------------------------------
// values
// ---------------------------------------------------------------------------

// Doc 63 §5.6 exempt (`mh_nil` through `mh_value_bool`): they build a value
// or read the value passed in, take no VM, and touch no heap object.

pub export fn mh_nil() mh_value {
    return toC(Value.nil());
}

pub export fn mh_bool(b: c_int) mh_value {
    return toC(Value.boolean(b != 0));
}

pub export fn mh_int(i: i64) mh_value {
    return toC(Value.int(i));
}

pub export fn mh_float(f: f64) mh_value {
    return toC(Value.float(f));
}

pub export fn mh_value_type(v: mh_value) mh_type {
    const val = fromC(v) orelse return .other;
    return typeOf(val);
}

/// Lua truthiness (nil/false are false, everything else true).
pub export fn mh_value_truthy(v: mh_value) c_int {
    const val = fromC(v) orelse return 0;
    return @intFromBool(val.isTruthy());
}

pub export fn mh_value_int(v: mh_value, out: ?*i64) mh_status {
    const o = out orelse return .err_api;
    const val = fromC(v) orelse return .err_api;
    if (val.tag != .int) return .err_api;
    o.* = val.asInt();
    return .ok;
}

/// Numeric read: accepts both int and float tags.
pub export fn mh_value_float(v: mh_value, out: ?*f64) mh_status {
    const o = out orelse return .err_api;
    const val = fromC(v) orelse return .err_api;
    o.* = switch (val.tag) {
        .int => @floatFromInt(val.asInt()),
        .float => val.asFloat(),
        else => return .err_api,
    };
    return .ok;
}

pub export fn mh_value_bool(v: mh_value, out: ?*c_int) mh_status {
    const o = out orelse return .err_api;
    const val = fromC(v) orelse return .err_api;
    if (val.tag != .boolean) return .err_api;
    o.* = @intFromBool(val.isTruthy());
    return .ok;
}

/// Borrowed string bytes — stable while the value stays rooted (non-moving
/// GC): hold the park (until the next idle entry) or a ref.
/// Doc 63 §5.6 exempt: reads the value passed in.
pub export fn mh_value_str(vm: ?*VmBox, v: mh_value, out: ?*mh_str) mh_status {
    const box = vm orelse return .err_api;
    const o = out orelse return .err_api;
    const val = fromC(v) orelse return badValue(box);
    const bytes = interp.strBytes(val) orelse {
        setLastError(box, "value is not a string");
        return .err_api;
    };
    o.* = asStr(bytes);
    return .ok;
}

/// Intern host bytes as a guest string (parked).
///
/// Doc 63 §5.6 exempt: an allocation (counted by `guard_host_epoch`'s budget
/// check), with no reentry, no collection and no change to an existing object.
pub export fn mh_string_new(vm: ?*VmBox, bytes: mh_str, out: ?*mh_value) mh_status {
    const box = vm orelse return .err_api;
    const o = out orelse return .err_api;
    const a = admit(box, .value);
    if (a == .refused) return refuseEntry(box);
    const b = strSlice(bytes) orelse return badStr(box);
    switch (a) {
        .refused => unreachable,
        inline else => |m| {
            if (parkClearOp(box, comptime m.mode())) |s| return s;
            putC(o, hostops.intern(&box.vm, comptime m.mode(), b) catch return oom(box));
        },
    }
    return .ok;
}

/// Borrowed bytes buffer slice — valid under VALUE LIFETIME until the next VM
/// call, buffer mutation, or GC.
/// Doc 63 §5.6 exempt: reads the value passed in.
pub export fn mh_value_bytes(vm: ?*VmBox, v: mh_value, out: ?*mh_str) mh_status {
    const box = vm orelse return .err_api;
    const o = out orelse return .err_api;
    const val = fromC(v) orelse return badValue(box);
    const b = bytes_obj.Bytes.asBytes(val) orelse {
        setLastError(box, "value is not bytes");
        return .err_api;
    };
    o.* = asStr(b.bytes());
    return .ok;
}

/// Copy host bytes into a new mutable guest `bytes` buffer (parked).
/// Doc 63 §5.6 exempt: an allocation with no reentry, no collection, and no
/// change to any existing object.
pub export fn mh_bytes_new(vm: ?*VmBox, data: mh_str, out: ?*mh_value) mh_status {
    const box = vm orelse return .err_api;
    const o = out orelse return .err_api;
    const a = admit(box, .value);
    if (a == .refused) return refuseEntry(box);
    const b = strSlice(data) orelse return badStr(box);
    switch (a) {
        .refused => unreachable,
        inline else => |m| {
            if (parkClearOp(box, comptime m.mode())) |s| return s;
            putC(o, hostops.bytesNew(&box.vm, comptime m.mode(), b) catch return oom(box));
        },
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// globals
// ---------------------------------------------------------------------------

pub export fn mh_global_get(vm: ?*VmBox, name: mh_str, out: ?*mh_value) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const o = out orelse return .err_api;
    const a = admit(box, .value);
    if (a == .refused) return refuseEntry(box);
    const n = strSlice(name) orelse return badStr(box);
    switch (a) {
        .refused => unreachable,
        inline else => |m| {
            if (parkClearOp(box, comptime m.mode())) |s| return s;
            putC(o, hostops.globalGet(&box.vm, comptime m.mode(), n) catch return oom(box));
        },
    }
    return .ok;
}

pub export fn mh_global_set(vm: ?*VmBox, name: mh_str, val: mh_value) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const a = admit(box, .value);
    if (a == .refused) return refuseEntry(box);
    const n = strSlice(name) orelse return badStr(box);
    const v = fromC(val) orelse return badValue(box);
    if (box.vm.globals.isReadonly()) return readonlyRefused(box);
    switch (a) {
        .refused => unreachable,
        inline else => |m| {
            if (parkClearOp(box, comptime m.mode())) |s| return s;
            hostops.globalSet(&box.vm, comptime m.mode(), n, v) catch return oom(box);
        },
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// refs (generational, doc 59 §3.2)
// ---------------------------------------------------------------------------

pub export fn mh_ref_create(vm: ?*VmBox, v: mh_value, out: ?*u64) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const o = out orelse return .err_api;
    const val = fromC(v) orelse return badValue(box);
    switch (admit(box, .always)) {
        .refused => unreachable,
        inline else => |m| o.* = hostops.refCreate(&box.vm, comptime m.mode(), val) catch return oom(box),
    }
    return .ok;
}

fn refSlot(box: *VmBox, ref: u64) ?*Vm.HostRefSlot {
    return hostops.refSlot(&box.vm, ref);
}

/// Doc 63 §5.6 exempt: reads a host ref slot.
pub export fn mh_ref_get(vm: ?*VmBox, ref: u64, out: ?*mh_value) mh_status {
    const box = vm orelse return .err_api;
    const o = out orelse return .err_api;
    const slot = refSlot(box, ref) orelse return staleRef(box);
    putC(o, slot.value);
    return .ok;
}

pub export fn mh_ref_free(vm: ?*VmBox, ref: u64) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const slot = refSlot(box, ref) orelse return staleRef(box);
    return refFree(box, slot, ref);
}

/// Free the live ref `ref`, whose slot is `slot`, logged if the session
/// records.
inline fn refFree(box: *VmBox, slot: *Vm.HostRefSlot, ref: u64) mh_status {
    switch (admit(box, .always)) {
        .refused => unreachable,
        inline else => |m| hostops.refFree(&box.vm, comptime m.mode(), slot, ref) catch |e| return opFailed(box, e),
    }
    return .ok;
}

fn staleRef(box: *VmBox) mh_status {
    setLastError(box, "stale or invalid mh_ref");
    return .err_api;
}

// ---------------------------------------------------------------------------
// host functions (doc 59 §3.5)
// ---------------------------------------------------------------------------

/// `mh_register_fn`'s flags (doc 86 §9.6). Their values are
/// `function.HostKind`'s.
pub const MH_FN_PURE: u32 = 1;
pub const MH_FN_EFFECT: u32 = 2;

comptime {
    std.debug.assert(MH_FN_PURE == @intFromEnum(function.HostKind.pure));
    std.debug.assert(MH_FN_EFFECT == @intFromEnum(function.HostKind.effect));
}

/// One `mh_register_fn` call (doc 86 §9.6): the embedder's callback and
/// what it promised about it. The `HostBinding` of the Native it made
/// points at it (`ctx`) and carries its `id`, which is what a keyframe
/// names the Native by. Individually allocated (from the VM's allocator,
/// so `mh_mem_stats` sees it), so the binding's pointer stays valid while
/// the box's table grows.
pub const Registration = struct {
    cfn: mh_host_fn,
    userdata: ?*anyopaque,
    user_destroy: ?mh_host_fn_destroy,
    kind: function.HostKind,
    /// The registered name, the registration's own copy: it may outlive
    /// the Native, whose name is the binding's.
    name: []u8,
    id: u64,
    box: *VmBox,
};

/// The box's registrations, by id (doc 86 §9.6). An id is a slot in the low
/// 32 bits and the slot's generation in the high 32, so a freed slot is
/// reused and the table grows only with the registrations alive at once,
/// while an id never names two registrations.
pub const Registrations = struct {
    slots: std.ArrayList(Slot) = .empty,
    /// Free slot indices. Its capacity is kept at least `slots.len`, so
    /// `release` (which runs in a GC sweep) never allocates.
    free: std.ArrayList(u32) = .empty,

    const Slot = struct {
        reg: ?*Registration = null,
        generation: u32 = 0,
    };

    fn idOf(slot: u32, generation: u32) u64 {
        return @as(u64, generation) << 32 | slot;
    }

    /// Take a slot for `reg` and stamp its id.
    fn add(self: *Registrations, backing: std.mem.Allocator, reg: *Registration) error{OutOfMemory}!void {
        if (self.free.pop()) |slot| {
            const s = &self.slots.items[slot];
            s.reg = reg;
            reg.id = idOf(slot, s.generation);
            return;
        }
        const slot = std.math.cast(u32, self.slots.items.len) orelse return error.OutOfMemory;
        try self.free.ensureTotalCapacity(backing, self.slots.items.len + 1);
        try self.slots.append(backing, .{ .reg = reg });
        reg.id = idOf(slot, 0);
    }

    /// The registration `id` names, if it is still registered.
    pub fn get(self: *const Registrations, id: u64) ?*Registration {
        const slot: u32 = @truncate(id);
        if (slot >= self.slots.items.len) return null;
        const s = self.slots.items[slot];
        if (s.generation != @as(u32, @truncate(id >> 32))) return null;
        return s.reg;
    }

    /// Free `id`'s slot; a later registration reuses it under a new
    /// generation.
    fn release(self: *Registrations, id: u64) void {
        const slot: u32 = @truncate(id);
        const s = &self.slots.items[slot];
        std.debug.assert(s.reg != null and s.generation == @as(u32, @truncate(id >> 32)));
        s.reg = null;
        s.generation +%= 1;
        self.free.appendAssumeCapacity(slot);
    }

    fn deinit(self: *Registrations, backing: std.mem.Allocator) void {
        self.slots.deinit(backing);
        self.free.deinit(backing);
    }
};

/// Run the embedder's destructor and free a registration.
fn releaseRegistration(reg: *Registration) void {
    const box = reg.box;
    box.registrations.release(reg.id);
    if (reg.user_destroy) |d| d(reg.userdata);
    const gpa = box.vm.gpa;
    gpa.free(reg.name);
    gpa.destroy(reg);
}

/// `HostBinding.destroy`: runs at GC time when the guest drops the last
/// reference to the Native (or at VM teardown), and releases the
/// registration.
///
/// Doc 86 §9.6: a replay calls a pure function again, so while a session
/// records, a pure registration outlives its Native until the session's
/// history no longer reaches back to the sweep (`DebugHooks.retain`).
fn cHostDestroy(ctx: ?*anyopaque) void {
    const reg: *Registration = @ptrCast(@alignCast(ctx.?));
    if (reg.kind == .pure) if (reg.box.vm.debug) |d| if (d.retain) |retain| {
        const res: interp.Retained = .{ .ctx = reg, .release = &releaseRetained, .bytes = @sizeOf(Registration) + reg.name.len };
        if (retain(d.ctx, &reg.box.vm, res)) return;
    };
    releaseRegistration(reg);
}

fn releaseRetained(ctx: *anyopaque) void {
    releaseRegistration(@ptrCast(@alignCast(ctx)));
}

/// `HostBinding.call`: the generic→C adaptation. A non-OK status raises a
/// located guest error carrying the `mh_error_set` message (so `pcall`
/// observes the embedder's text, not a generic HostError — doc 59 §3.5).
fn cHostCall(ctx: ?*anyopaque, vm_opaque: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const h: *Registration = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(@as(*Vm, @ptrCast(@alignCast(vm_opaque))) == &h.box.vm);
    return callIn(h.box, h, args, out);
}

/// Call `h`'s callback with `box` as its `mh_vm`: the registration's own
/// box, or a scratch box a replay runs in (doc 86 §9.6).
inline fn callIn(box: *VmBox, h: *Registration, args: []const Value, out: []Value) anyerror!usize {
    if (h.kind == .effect and box.live == null and recording(box)) return callEffectRecorded(box, h, args, out);
    return hostResult(box, runHostFn(box, h, args, out), "host function error");
}

/// Doc 86 §9.6: an `MH_FN_EFFECT` function's call while the session
/// records. The call and what it ended with are logged (`host_call`,
/// `host_return`), and what the host does inside it is logged between them,
/// so a replay repeats the call's effects without calling it.
noinline fn callEffectRecorded(box: *VmBox, h: *Registration, args: []const Value, out: []Value) anyerror!usize {
    const msg = "host function error";
    try hostops.hostCall(&box.vm, h.id, args);
    const r = runHostFn(box, h, args, out);
    hostops.hostReturn(&box.vm, r.outcome, out[0..r.n], hostMessage(box, r, msg));
    return hostResult(box, r, msg);
}

/// How a host callback ended, before it is turned into the call's result
/// or error (`hostResult`).
const HostResult = struct {
    outcome: hostrec.HostOutcome,
    /// The results it wrote, for `.ok`.
    n: usize = 0,
};

inline fn runHostFn(box: *VmBox, h: *Registration, args: []const Value, out: []Value) HostResult {
    var nres: usize = 0;
    const st = if (h.kind == .pure) callPure(box, h, args, out, &nres) else h.cfn(
        box,
        h.userdata,
        if (args.len > 0) @ptrCast(args.ptr) else null,
        args.len,
        if (out.len > 0) @ptrCast(out.ptr) else null,
        out.len,
        &nres,
    );
    // Doc 65 §7: a nested entry hit `os.exit`; it ends this call's caller too,
    // whatever the callback returned. Not catchable, so it unwinds to the
    // outermost entry, which clears it.
    if (box.exit_pending) return .{ .outcome = .exit };
    // Doc 86 §9.4: likewise a debugger's terminate a nested entry met.
    if (box.block.terminate) return .{ .outcome = .terminated };
    // Likewise a nested entry's fatal error: no `pcall` may catch it, and no
    // `__close` may run after it.
    if (box.block.fatal) return .{ .outcome = .fatal };
    if (st != .ok) return .{ .outcome = .failed };
    // Validate what the C side wrote before it becomes guest state.
    const n = @min(nres, out.len);
    const raw: [*]const mh_value = @ptrCast(out.ptr);
    for (raw[0..n]) |cv| {
        if (fromC(cv) == null) return .{ .outcome = .bad_result };
    }
    return .{ .outcome = .ok, .n = n };
}

/// The message a failed callback raises: the one staged with
/// `mh_error_set`, else `default`. Empty for any other outcome.
inline fn hostMessage(box: *const VmBox, r: HostResult, comptime default: []const u8) []const u8 {
    if (r.outcome != .failed) return "";
    return if (box.host_error.items.len > 0) box.host_error.items else default;
}

/// A host callback's outcome as its result count or the error it raises.
inline fn hostResult(box: *VmBox, r: HostResult, comptime default: []const u8) anyerror!usize {
    switch (r.outcome) {
        .ok => return r.n,
        .exit => return error.Exit,
        .terminated => return error.DebugTerminated,
        .fatal => return box.fatal_error,
        .bad_result => return error.TypeError,
        .failed => {
            const e = box.vm.raiseLocatedError(hostMessage(box, r, default), 1);
            box.host_error.clearRetainingCapacity();
            return e;
        },
    }
}

/// Doc 86 §9.6: an `MH_FN_PURE` function's call, held to its contract
/// whether or not a debugger records: the box is in pure mode (only
/// `.value` entries), guest code cannot run (`Vm.host_flags.guest_calls_refused`),
/// and `mh_last_error` shows only the failures of the call's own API
/// calls, the box's own message being put back afterwards. A pure
/// function cannot run guest code, so it never nests; the saves are for
/// the shape of the code, not for a case that occurs.
noinline fn callPure(box: *VmBox, h: *Registration, args: []const Value, out: []Value, nres: *usize) mh_status {
    const was_pure = box.block.pure;
    const was_refused = box.vm.host_flags.guest_calls_refused;
    const outer_error = box.last_error;
    box.last_error = .empty;
    box.block.pure = true;
    box.vm.host_flags.guest_calls_refused = true;
    defer {
        box.block.pure = was_pure;
        box.vm.host_flags.guest_calls_refused = was_refused;
        box.last_error.deinit(box.backing);
        box.last_error = outer_error;
    }
    return h.cfn(
        box,
        h.userdata,
        if (args.len > 0) @ptrCast(args.ptr) else null,
        args.len,
        if (out.len > 0) @ptrCast(out.ptr) else null,
        out.len,
        nres,
    );
}

// ---------------------------------------------------------------------------
// scratch boxes (doc 86 §9.6)
// ---------------------------------------------------------------------------

/// The history's maker of scratch VMs for the session recording `box`: each
/// keyframe is restored into a scratch box of its own, whose host natives
/// call `box`'s registrations with the scratch box as their `mh_vm`.
pub fn scratchFor(box: *VmBox) history.Scratch {
    return .{ .ctx = box, .restore = &scratchRestore, .drop = &scratchDrop, .host = &scratchHostFor };
}

fn scratchRestore(ctx: *anyopaque, gpa: std.mem.Allocator, bytes: []const u8, program: keyframeser.Program, natives: keyframeser.NativeRegistry) keyframeser.RestoreError!*Vm {
    const live: *VmBox = @ptrCast(@alignCast(ctx));
    const sb = try gpa.create(VmBox);
    errdefer gpa.destroy(sb);
    // No real OS behind it (`real_sys` stays unset): a replay's system
    // effects come from the log.
    sb.* = .{
        .backing = gpa,
        .tracking = mem.TrackingAllocator.init(gpa),
        .vm = undefined,
        .out_sink = undefined,
        .err_sink = undefined,
        .live = live,
    };
    var with_host = natives;
    with_host.host = .{ .ctx = sb, .bind = &scratchBind };
    sb.ids = .{ .gpa = sb.tracking.allocator() };
    // A failed restore leaves the index empty: nothing to free.
    try keyframeser.restoreIntoIndexed(&sb.vm, sb.tracking.allocator(), bytes, program, with_host, &sb.ids);
    sb.out_sink = io.Writer.Allocating.init(sb.tracking.allocator());
    sb.err_sink = io.Writer.Allocating.init(sb.tracking.allocator());
    sb.vm.out = &sb.out_sink.writer;
    sb.vm.err = &sb.err_sink.writer;
    // Doc 86 §9.6: the live box's effect functions and wait are replayed
    // from the log when it logs them; the wait a `set_wait` record or the
    // keyframe installs is this box's own.
    sb.vm.host_flags.logged = live.vm.host_flags.logged;
    sb.host_wait = .{ .ctx = sb, .wait = &scratchWait };
    return &sb.vm;
}

fn scratchDrop(_: *anyopaque, vm: *Vm) void {
    const sb: *VmBox = @fieldParentPtr("vm", vm);
    std.debug.assert(sb.live != null);
    const gpa = sb.backing;
    sb.vm.deinit();
    // After the VM, whose teardown frees objects without a sweep.
    sb.ids.deinit();
    sb.registrations.deinit(gpa);
    sb.out_sink.deinit();
    sb.err_sink.deinit();
    sb.last_error.deinit(gpa);
    sb.host_error.deinit(gpa);
    gpa.destroy(sb);
}

/// A scratch box's binding of one of the live box's registrations. Its
/// destroy frees only this context, never the host's userdata: the live
/// registration still owns that.
const ScratchHost = struct {
    /// Set for a pure registration only, the one kind a replay calls (the
    /// live run retains it while history reaches its Native). A replay
    /// performs an effect one's records (`scratchEffect`), and stops at a
    /// plain one before calling it (`Vm.callHostNative`).
    reg: ?*Registration,
    registration: u64,
    kind: function.HostKind,
    box: *VmBox,
    gpa: std.mem.Allocator,
};

/// `NativeRegistry.host` for a scratch box. A pure registration must still
/// be there; an effect or plain one may have been released, since only its
/// kind matters to a replay. Null (the restore fails with `UnknownNative`)
/// for a registration of another kind, or a pure one that was released.
fn scratchBind(ctx: *anyopaque, gpa: std.mem.Allocator, registration: u64, kind: function.HostKind) std.mem.Allocator.Error!?*function.HostBinding {
    const sb: *VmBox = @ptrCast(@alignCast(ctx));
    const reg = sb.live.?.registrations.get(registration);
    if (reg) |r| if (r.kind != kind) return null;
    if (kind == .pure and reg == null) return null;
    const sh = try gpa.create(ScratchHost);
    errdefer gpa.destroy(sh);
    sh.* = .{ .reg = if (kind == .pure) reg else null, .registration = registration, .kind = kind, .box = sb, .gpa = gpa };
    // The name is seen only when the native is called (an argument error,
    // a traceback row), which a replay does only for a pure one.
    const name = try gpa.dupe(u8, if (reg) |r| r.name else "(released host function)");
    errdefer gpa.free(name);
    const b = try gpa.create(function.HostBinding);
    b.* = .{
        .call = &scratchHostCall,
        .ctx = sh,
        .destroy = &scratchHostDestroy,
        .name = name,
        .registration = registration,
        .kind = kind,
    };
    return b;
}

fn scratchHostCall(ctx: ?*anyopaque, vm_opaque: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const sh: *ScratchHost = @ptrCast(@alignCast(ctx.?));
    std.debug.assert(@as(*Vm, @ptrCast(@alignCast(vm_opaque))) == &sh.box.vm);
    switch (sh.kind) {
        .pure => {
            const h = sh.reg.?;
            std.debug.assert(h.kind == .pure);
            return callIn(sh.box, h, args, out);
        },
        .effect => return scratchEffect(sh.box, sh.registration, args, out),
        // Reached only with no session to stop the replay before the call.
        .plain => return divergedIn(&sh.box.vm, "the guest called a host function that cannot be replayed (neither MH_FN_PURE nor MH_FN_EFFECT)"),
    }
}

/// Doc 86 §9.6: the guest called an `MH_FN_EFFECT` function in a replay.
/// It is not called: what the host did inside the live call is performed
/// from the log, and the call returns what the live one returned.
fn scratchEffect(sb: *VmBox, registration: u64, args: []const Value, out: []Value) anyerror!usize {
    const vm = &sb.vm;
    return switch (try hostreplay.hostCall(vm, scratchHost(sb), registration, args, out)) {
        .diverged => |what| divergedIn(vm, what),
        .returned => |r| replayedResult(vm, r.outcome, r.n, r.message),
    };
}

/// `Vm.host_wait` of a scratch box: the live wait's call, replayed as an
/// effect function's is.
fn scratchWait(ctx: *anyopaque, vm: *Vm) anyerror!void {
    const sb: *VmBox = @ptrCast(@alignCast(ctx));
    std.debug.assert(vm == &sb.vm);
    _ = switch (try hostreplay.hostCall(vm, scratchHost(sb), hostrec.wait_registration, &.{}, &.{})) {
        .diverged => |what| return divergedIn(vm, what),
        .returned => |r| try replayedResult(vm, r.outcome, r.n, r.message),
    };
}

/// A replayed host call's outcome as its result count or the error it
/// raises, as `hostResult` turned the live one's.
fn replayedResult(vm: *Vm, outcome: hostrec.HostOutcome, n: usize, message: []const u8) anyerror!usize {
    return switch (outcome) {
        .ok => n,
        .exit => error.Exit,
        .terminated => error.DebugTerminated,
        // Any error nothing may catch ends the replay as the live run ended.
        .fatal => error.OutOfMemory,
        .bad_result => error.TypeError,
        .failed => vm.raiseLocatedError(message, 1),
    };
}

/// A replay inside guest code met a record it could not follow: the
/// session ends the replay (`DebugHooks.diverged`); with none, it fails
/// as a replay that met another effect does.
fn divergedIn(vm: *Vm, what: []const u8) anyerror {
    if (vm.debug) |d| if (d.diverged) |f| return f(d.ctx, vm, what);
    return error.EffectKindMismatch;
}

/// What a replay needs of a scratch box (`hostreplay.Host`).
fn scratchHost(sb: *VmBox) hostreplay.Host {
    return .{ .ctx = sb, .bind = &scratchBind, .wait = &scratchWaitOf };
}

fn scratchWaitOf(ctx: *anyopaque) *interp.HostWait {
    const sb: *VmBox = @ptrCast(@alignCast(ctx));
    return &sb.host_wait;
}

/// `history.Scratch.host`: the host side of scratch VM `vm`.
fn scratchHostFor(_: *anyopaque, vm: *Vm) hostreplay.Host {
    return scratchHost(@fieldParentPtr("vm", vm));
}

fn scratchHostDestroy(ctx: ?*anyopaque) void {
    const sh: *ScratchHost = @ptrCast(@alignCast(ctx.?));
    sh.gpa.destroy(sh);
}

/// Stage the message for the next failing return from a host callback.
///
/// Doc 63 §5.6 exempt: stages text in the box's `host_error` buffer (the
/// box's backing allocator, not the GC heap). Only a failing return raises,
/// so it changes no guest state and nothing a trace relies on.
pub export fn mh_error_set(vm: ?*VmBox, msg: mh_str) void {
    const box = vm orelse return;
    const m = strSlice(msg) orelse return;
    box.host_error.clearRetainingCapacity();
    box.host_error.appendSlice(box.backing, m) catch {};
}

pub export fn mh_register_fn(vm: ?*VmBox, name: mh_str, flags: u32, cfn: ?mh_host_fn, userdata: ?*anyopaque, destroy: ?mh_host_fn_destroy) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const a = admit(box, .other);
    if (a == .refused) return refuseEntry(box);
    const f = cfn orelse return .err_api;
    // Doc 86 §9.6: at most one flag, and no unknown bit.
    const kind: function.HostKind = switch (flags) {
        0 => .plain,
        MH_FN_PURE => .pure,
        MH_FN_EFFECT => .effect,
        else => {
            setLastErrorFmt(box, "invalid host function flags {d} (MH_FN_PURE, MH_FN_EFFECT or 0)", .{flags});
            return .err_api;
        },
    };
    const n = strSlice(name) orelse return badStr(box);
    if (n.len == 0) {
        setLastError(box, "empty host function name");
        return .err_api;
    }
    // Doc 59 §3.5 / codex #8: a name colliding with a builtin would silently
    // restore AS the builtin from a future keyframe — reject outright. Bare
    // names check the installed-global namespace (which includes module
    // tables like `string`); dotted names check the registry's qualified
    // names (`string.format`).
    for (interp.base_natives) |bn| {
        if (std.mem.eql(u8, bn.name, n)) return nameCollision(box, n);
    }
    for (interp.builtin_global_names) |g| {
        if (std.mem.eql(u8, g, n)) return nameCollision(box, n);
    }
    if (std.mem.indexOfScalar(u8, n, '.')) |dot| {
        const field = n[dot + 1 ..];
        if (dot == 0 or field.len == 0 or std.mem.indexOfScalar(u8, field, '.') != null) {
            setLastError(box, "host function name must be 'name' or 'module.field'");
            return .err_api;
        }
    }
    switch (a) {
        .refused => unreachable,
        inline else => |m| return registerFn(box, comptime m.mode(), n, kind, f, userdata, destroy),
    }
}

fn registerFn(box: *VmBox, comptime mode: hostops.Mode, n: []const u8, kind: function.HostKind, f: mh_host_fn, userdata: ?*anyopaque, destroy: ?mh_host_fn_destroy) mh_status {
    if (parkClearOp(box, mode)) |s| return s;
    const gpa = box.vm.gpa;

    // Until the Native owns the binding, a failure frees what exists so
    // far; the registration is released (its slot freed) without running
    // the embedder's destructor, as before any registration existed.
    const reg = gpa.create(Registration) catch return oom(box);
    reg.* = .{ .cfn = f, .userdata = userdata, .user_destroy = null, .kind = kind, .name = &.{}, .id = undefined, .box = box };
    reg.name = gpa.dupe(u8, n) catch {
        gpa.destroy(reg);
        return oom(box);
    };
    box.registrations.add(box.backing, reg) catch {
        gpa.free(reg.name);
        gpa.destroy(reg);
        return oom(box);
    };
    const binding = gpa.create(function.HostBinding) catch {
        releaseRegistration(reg);
        return oom(box);
    };
    const name_copy = gpa.dupe(u8, n) catch {
        gpa.destroy(binding);
        releaseRegistration(reg);
        return oom(box);
    };
    binding.* = .{
        .call = &cHostCall,
        .ctx = reg,
        .destroy = &cHostDestroy,
        .name = name_copy,
        .registration = reg.id,
        .kind = kind,
    };
    // Once the Native exists it owns the binding and the registration: a
    // later failure leaves an unreferenced heap Native whose sweep runs the
    // embedder's destructor — no leak, no double free.
    const r = hostops.register(&box.vm, mode, binding, n) catch {
        reg.user_destroy = destroy;
        return oom(box);
    };
    switch (r) {
        .no_native => {
            gpa.free(name_copy);
            gpa.destroy(binding);
            releaseRegistration(reg);
            return oom(box);
        },
        .readonly => {
            reg.user_destroy = destroy;
            return readonlyRefused(box);
        },
        .ok => {
            reg.user_destroy = destroy;
            return .ok;
        },
    }
}

fn nameCollision(box: *VmBox, name: []const u8) mh_status {
    setLastErrorFmt(box, "'{s}' collides with a builtin name", .{name});
    return .err_api;
}

// ---------------------------------------------------------------------------
// tables
// ---------------------------------------------------------------------------

/// Resolve a C value to a `*Table`, deflating a grid first (doc 14's gate:
/// any bare host access sees real row tables, never `row_view`s). Null for
/// a value that is not a table.
fn tableOf(box: *VmBox, comptime mode: hostops.Mode, v: Value) hostops.OpError!?*Table {
    if (!v.isHeap() or v.heapType() != .table) return null;
    const t = Table.fromHeader(v.asHeap());
    try hostops.deflate(&box.vm, mode, t);
    return t;
}

fn notTable(box: *VmBox) mh_status {
    setLastError(box, "value is not a table");
    return .err_api;
}

/// Doc 63 §5.6 exempt: allocates an empty table (counted by the budget
/// check), with no reentry, no collection and no change to an existing object.
pub export fn mh_table_new(vm: ?*VmBox, out: ?*mh_value) mh_status {
    const box = vm orelse return .err_api;
    const o = out orelse return .err_api;
    switch (admit(box, .value)) {
        .refused => return refuseEntry(box),
        inline else => |m| {
            if (parkClearOp(box, comptime m.mode())) |s| return s;
            putC(o, hostops.tableNew(&box.vm, comptime m.mode()) catch return oom(box));
        },
    }
    return .ok;
}

pub export fn mh_table_get(vm: ?*VmBox, tbl: mh_value, key: mh_value, out: ?*mh_value) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const o = out orelse return .err_api;
    const a = admit(box, .value);
    if (a == .refused) return refuseEntry(box);
    const tv = fromC(tbl) orelse return badValue(box);
    const kv = fromC(key) orelse return badValue(box);
    if (a == .record) return tableGetRecorded(box, tv, kv, o);
    parkClearIfIdle(box);
    if (park(box, tv) != .ok) return .err_oom;
    if (park(box, kv) != .ok) return .err_oom;
    // Metamethod-aware (guest `t[k]` semantics) — may run guest code, so a
    // protected entry.
    const ed = box.vm.depth;
    const et = box.vm.stack_top;
    const v = box.vm.indexGet(tv, kv) catch |e| return leave(box, guestFault(box, ed, et, e));
    if (park(box, v) != .ok) return leave(box, .err_oom);
    const st = leave(box, .ok);
    if (st == .ok) putC(o, v);
    return st;
}

noinline fn tableGetRecorded(box: *VmBox, tv: Value, kv: Value, o: *mh_value) mh_status {
    if (parkClearOp(box, .record)) |s| return s;
    const out, const v = hostops.indexGet(&box.vm, .record, tv, kv, faultSink(box)) catch |e| return opFailed(box, e);
    const st = settled(box, out);
    if (st == .ok) putC(o, v);
    return st;
}

pub export fn mh_table_set(vm: ?*VmBox, tbl: mh_value, key: mh_value, val: mh_value) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const a = admit(box, .value);
    if (a == .refused) return refuseEntry(box);
    const tv = fromC(tbl) orelse return badValue(box);
    const kv = fromC(key) orelse return badValue(box);
    const vv = fromC(val) orelse return badValue(box);
    if (a == .record) {
        if (parkClearOp(box, .record)) |s| return s;
        const out = hostops.indexSet(&box.vm, .record, tv, kv, vv, faultSink(box)) catch |e| return opFailed(box, e);
        return settled(box, out);
    }
    parkClearIfIdle(box);
    if (park(box, tv) != .ok) return .err_oom;
    if (park(box, kv) != .ok) return .err_oom;
    if (park(box, vv) != .ok) return .err_oom;
    const ed = box.vm.depth;
    const et = box.vm.stack_top;
    box.vm.indexSet(tv, kv, vv) catch |e| return leave(box, guestFault(box, ed, et, e));
    return leave(box, .ok);
}

/// Raw length (the `#` border for tables). No `__len` dispatch in v1.
pub export fn mh_table_len(vm: ?*VmBox, tbl: mh_value, out: ?*i64) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const o = out orelse return .err_api;
    const tv = fromC(tbl) orelse return badValue(box);
    const t = switch (admit(box, .always)) {
        .refused => unreachable,
        inline else => |m| (tableOf(box, comptime m.mode(), tv) catch |e| return opFailed(box, e)) orelse return notTable(box),
    };
    o.* = @intCast(t.length());
    return .ok;
}

pub export fn mh_table_metatable_get(vm: ?*VmBox, tbl: mh_value, out: ?*mh_value) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const o = out orelse return .err_api;
    const tv = fromC(tbl) orelse return badValue(box);
    switch (admit(box, .always)) {
        .refused => unreachable,
        inline else => |m| {
            const t = (tableOf(box, comptime m.mode(), tv) catch |e| return opFailed(box, e)) orelse return notTable(box);
            putC(o, hostops.metatableGet(&box.vm, comptime m.mode(), t) catch return oom(box));
        },
    }
    return .ok;
}

/// Set (table metatable) or clear (nil) a metatable. No `__metatable`
/// protection in v1 (the host is trusted — it owns the VM); a frozen table
/// refuses, as Luau's `lua_setmetatable` (doc 76 §5).
pub export fn mh_table_metatable_set(vm: ?*VmBox, tbl: mh_value, mt: mh_value) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const a = admit(box, .value);
    if (a == .refused) return refuseEntry(box);
    const tv = fromC(tbl) orelse return badValue(box);
    const mv = fromC(mt) orelse return badValue(box);
    switch (a) {
        .refused => unreachable,
        inline else => |m| return metatableSet(box, comptime m.mode(), tv, mv),
    }
}

fn metatableSet(box: *VmBox, comptime mode: hostops.Mode, tv: Value, mv: Value) mh_status {
    const t = (tableOf(box, mode, tv) catch |e| return opFailed(box, e)) orelse return notTable(box);
    if (t.isReadonly()) return readonlyRefused(box);
    const m: ?*Table = if (mv.isNil()) null else (tableOf(box, mode, mv) catch |e| return opFailed(box, e)) orelse {
        setLastError(box, "metatable must be a table or nil");
        return .err_api;
    };
    hostops.metatableSet(&box.vm, mode, t, m) catch |e| return opFailed(box, e);
    return .ok;
}

// ---------------------------------------------------------------------------
// table iteration (doc 59 §3.4 — O(1) per step over snapshotted keys)
// ---------------------------------------------------------------------------

pub export fn mh_table_iter_new(vm: ?*VmBox, tbl: mh_value, out: ?**IterBox) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const o = out orelse return .err_api;
    const a = admit(box, .value);
    if (a == .refused) return refuseEntry(box);
    const tv = fromC(tbl) orelse return badValue(box);
    switch (a) {
        .refused => unreachable,
        inline else => |m| return iterNew(box, comptime m.mode(), tv, o),
    }
}

/// Materialize the key order (`hostops.iterNew`), then make the host's
/// handle for it.
fn iterNew(box: *VmBox, comptime mode: hostops.Mode, tv: Value, o: **IterBox) mh_status {
    if (parkClearOp(box, mode)) |s| return s;
    if (!tv.isHeap() or tv.heapType() != .table) return notTable(box);
    const t = Table.fromHeader(tv.asHeap());
    // Box-side, and first: once the refs exist, a failure here would have
    // to free them again.
    const ib = box.backing.create(IterBox) catch return oom(box);
    const it = hostops.iterNew(&box.vm, mode, tv, t) catch {
        box.backing.destroy(ib);
        return oom(box);
    };
    ib.* = .{ .owner = box, .tbl_ref = it.tbl_ref, .keys_ref = it.keys_ref, .len = it.count };
    o.* = ib;
    return .ok;
}

/// Advance: writes the next live `(key, value)` pair and `*done = 0`, or
/// `*done = 1` at the end. Values are read live (raw get); keys deleted since
/// `iter_new` are skipped. Both outputs are parked.
pub export fn mh_table_iter_next(vm: ?*VmBox, iter: ?*IterBox, key: ?*mh_value, val: ?*mh_value, done: ?*c_int) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const ib = iter orelse return .err_api;
    const ko = key orelse return .err_api;
    const vo = val orelse return .err_api;
    const do = done orelse return .err_api;
    if (ib.owner != box) {
        setLastError(box, "iterator belongs to a different VM");
        return .err_api;
    }
    switch (admit(box, .always)) {
        .refused => unreachable,
        inline else => |m| return iterNext(box, comptime m.mode(), ib, ko, vo, do),
    }
}

fn iterNext(box: *VmBox, comptime mode: hostops.Mode, ib: *IterBox, ko: *mh_value, vo: *mh_value, do: *c_int) mh_status {
    const tbl_slot = refSlot(box, ib.tbl_ref) orelse return staleRef(box);
    const keys_slot = refSlot(box, ib.keys_ref) orelse return staleRef(box);
    const t = (tableOf(box, mode, tbl_slot.value) catch |e| return opFailed(box, e)) orelse return staleRef(box);
    const kt = (tableOf(box, mode, keys_slot.value) catch |e| return opFailed(box, e)) orelse return staleRef(box);
    const refs: hostops.Iter = .{ .tbl_ref = ib.tbl_ref, .keys_ref = ib.keys_ref, .count = ib.len };
    const pair = hostops.iterNext(&box.vm, mode, refs, t, kt, &ib.idx) catch return oom(box);
    if (pair) |kv| {
        putC(ko, kv[0]);
        putC(vo, kv[1]);
        do.* = 0;
    } else {
        putC(ko, Value.nil());
        putC(vo, Value.nil());
        do.* = 1;
    }
    return .ok;
}

/// On a failure (the session could not log a free) the iterator is still
/// valid, and may be freed again.
pub export fn mh_table_iter_free(vm: ?*VmBox, iter: ?*IterBox) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    const ib = iter orelse return .ok;
    if (ib.owner != box) {
        setLastError(box, "iterator belongs to a different VM");
        return .err_api;
    }
    // A ref already freed (by a failed free's first half) is skipped.
    if (refSlot(box, ib.tbl_ref)) |slot| {
        const st = refFree(box, slot, ib.tbl_ref);
        if (st != .ok) return st;
    }
    if (refSlot(box, ib.keys_ref)) |slot| {
        const st = refFree(box, slot, ib.keys_ref);
        if (st != .ok) return st;
    }
    box.backing.destroy(ib);
    return .ok;
}

// ---------------------------------------------------------------------------
// Debugging (doc 86 §9.4)
// ---------------------------------------------------------------------------

pub const mh_debug_wait_fn = *const fn (userdata: ?*anyopaque) callconv(.c) c_int;
pub const mh_debug_write_fn = *const fn (userdata: ?*anyopaque, bytes: ?[*]const u8, len: usize) callconv(.c) void;

pub const mh_debug_opts = extern struct {
    wait: ?mh_debug_wait_fn = null,
    write: ?mh_debug_write_fn = null,
    userdata: ?*anyopaque = null,
    source_root: mh_str = .{},
};

/// The `mh_debug` handle: the pump, and the host's transport. The box's
/// backing allocator owns it (doc 86 §9.4: never the VM's tracking one,
/// which is not thread-safe, and `feed` allocates from any thread).
pub const DebugHandle = struct {
    box: *VmBox,
    pump: Pump,
    wait: mh_debug_wait_fn,
    write: mh_debug_write_fn,
    userdata: ?*anyopaque,
    /// `mh_debug_attach_tcp`'s helper, whose callbacks `wait` and `write`
    /// are.
    tcp: ?*debug_tcp.Server = null,
    /// Detached while its session was in use (`mh_debug_detach` on a busy
    /// VM): the session has ended, the host's callbacks are never called
    /// again, and the outermost entry's exit frees the handle.
    detach_pending: bool = false,

    /// The host's `wait`, with every entry but feed and close refused.
    fn waitFn(ctx: *anyopaque) bool {
        const h: *DebugHandle = @ptrCast(@alignCast(ctx));
        if (h.detach_pending) return true;
        h.box.block.servicing = true;
        defer h.box.block.servicing = false;
        return h.wait(h.userdata) != 0;
    }

    fn writeFn(ctx: *anyopaque, bytes: []const u8) void {
        const h: *DebugHandle = @ptrCast(@alignCast(ctx));
        if (h.detach_pending) return;
        h.box.block.servicing = true;
        defer h.box.block.servicing = false;
        h.write(h.userdata, bytes.ptr, bytes.len);
    }
};

pub export fn mh_debug_attach(vm: ?*VmBox, opts: ?*const mh_debug_opts, out: ?*?*DebugHandle) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    if (checkFatal(box, .other)) |st| return st;
    const o = opts orelse {
        setLastError(box, "mh_debug_attach needs options");
        return .err_api;
    };
    const dst = out orelse {
        setLastError(box, "mh_debug_attach needs somewhere to put the handle");
        return .err_api;
    };
    const wait = o.wait orelse {
        setLastError(box, "mh_debug_attach needs a wait callback");
        return .err_api;
    };
    const write = o.write orelse {
        setLastError(box, "mh_debug_attach needs a write callback");
        return .err_api;
    };
    if (box.debug_handle != null) {
        setLastError(box, "a debugger is already attached to this VM");
        return .err_api;
    }
    const root = strSlice(o.source_root) orelse {
        setLastError(box, "mh_debug_attach: the source root is not a valid string");
        return .err_api;
    };
    const h = newDebugHandle(box, wait, write, o.userdata, root) orelse return oom(box);
    box.debug_handle = h;
    dst.* = h;
    return .ok;
}

fn newDebugHandle(box: *VmBox, wait: mh_debug_wait_fn, write: mh_debug_write_fn, userdata: ?*anyopaque, root: []const u8) ?*DebugHandle {
    const h = box.backing.create(DebugHandle) catch return null;
    h.* = .{ .box = box, .pump = undefined, .wait = wait, .write = write, .userdata = userdata };
    h.pump = Pump.init(box.backing, &box.vm, .{
        .ctx = h,
        .wait = DebugHandle.waitFn,
        .write = DebugHandle.writeFn,
    }, if (root.len == 0) null else root) catch {
        box.backing.destroy(h);
        return null;
    };
    // Doc 86 §9.6: a session keeps history by having the box log its host
    // operations, replayed in scratch boxes of this one.
    h.pump.recorder = .{ .ctx = box, .record = &debugRecord, .scratch = scratchFor(box) };
    return h;
}

fn debugRecord(ctx: *anyopaque, on: bool) void {
    setRecording(@ptrCast(@alignCast(ctx)), on);
}

fn freeDebugHandle(h: *DebugHandle) void {
    h.pump.detach();
    if (h.tcp) |s| s.stop();
    h.pump.deinit();
    h.box.backing.destroy(h);
}

/// Doc 86 §9.4: a handle whose client connects to 127.0.0.1:`port` (0: the
/// OS picks one, returned in `*bound`). The helper's own threads accept and
/// feed; the host only polls.
pub export fn mh_debug_attach_tcp(vm: ?*VmBox, port: u16, source_root: mh_str, bound: ?*u16, out: ?*?*DebugHandle) mh_status {
    const box = vm orelse return .err_api;
    bumpEpoch(box);
    if (checkFatal(box, .other)) |st| return st;
    const dst = out orelse {
        setLastError(box, "mh_debug_attach_tcp needs somewhere to put the handle");
        return .err_api;
    };
    if (box.debug_handle != null) {
        setLastError(box, "a debugger is already attached to this VM");
        return .err_api;
    }
    const root = strSlice(source_root) orelse {
        setLastError(box, "mh_debug_attach_tcp: the source root is not a valid string");
        return .err_api;
    };
    const h = newDebugHandle(box, debug_tcp.Server.waitC, debug_tcp.Server.writeC, null, root) orelse return oom(box);
    const s = debug_tcp.Server.start(box.backing, &h.pump, port) catch |e| {
        h.pump.deinit();
        box.backing.destroy(h);
        return switch (e) {
            error.OutOfMemory => oom(box),
            error.AddressInUse => blk: {
                setLastError(box, "mh_debug_attach_tcp: the port is in use");
                break :blk .err_api;
            },
            else => blk: {
                setLastError(box, @errorName(e));
                break :blk .err_api;
            },
        };
    };
    h.tcp = s;
    h.userdata = s;
    box.debug_handle = h;
    if (bound) |b| b.* = s.port;
    dst.* = h;
    return .ok;
}

// Doc 63 §5.6 exempt (`mh_debug_feed`, `mh_debug_close`): they run on any
// thread and touch only the handle's queue, never the VM. They set no last
// error, which is the VM thread's.

pub export fn mh_debug_feed(d: ?*DebugHandle, bytes: ?[*]const u8, len: usize) mh_status {
    const h = d orelse return .err_api;
    // A TCP handle's helper is its only feeder (one connection's bytes).
    if (h.tcp != null) return .err_api;
    if (len == 0) return .ok;
    const b = bytes orelse return .err_api;
    h.pump.feed(b[0..len]) catch |e| return switch (e) {
        error.QueueFull => .err_api,
        error.OutOfMemory => .err_oom,
    };
    return .ok;
}

pub export fn mh_debug_close(d: ?*DebugHandle) mh_status {
    const h = d orelse return .err_api;
    if (h.tcp != null) return .err_api;
    h.pump.close();
    return .ok;
}

pub export fn mh_debug_poll(d: ?*DebugHandle) mh_status {
    const h = d orelse return .err_api;
    const box = h.box;
    bumpEpoch(box);
    if (checkFatal(box, .other)) |st| return st;
    if (!vmIdle(box)) {
        setLastError(box, "mh_debug_poll while the VM is executing");
        return .err_api;
    }
    h.pump.poll() catch return oom(box);
    return .ok;
}

/// Doc 86 §9.4. On an idle VM, or with no session attached, the handle is
/// freed now. A session in use (the VM busy in a callback, or the host
/// inside its own `wait` or `write`) cannot be torn down under its own
/// frames: it ends now, as if its client had gone, and the outermost
/// entry's exit (`leaveDebugged`) frees the handle. Either way the host's
/// callbacks are not called again once this returns.
pub export fn mh_debug_detach(d: ?*DebugHandle) mh_status {
    const h = d orelse return .err_api;
    const box = h.box;
    bumpEpoch(box);
    // Doc 86 §9.6: box-level state a replay does not repeat.
    if (box.block.pure) return refusePure(box);
    if (h.detach_pending) return .ok;
    if (!h.pump.attached() or (vmIdle(box) and !box.block.servicing)) {
        box.debug_handle = null;
        freeDebugHandle(h);
        return .ok;
    }
    h.detach_pending = true;
    if (h.tcp) |s| {
        s.stop();
        h.tcp = null;
    }
    h.pump.close();
    return .ok;
}

test {
    _ = @import("capi_test.zig");
    _ = @import("capi_close_test.zig");
    _ = @import("capi_fatal_test.zig");
    _ = @import("capi_hostcall_test.zig");
    _ = @import("capi_epoch_test.zig");
    _ = @import("capi_suspend_test.zig");
    _ = @import("capi_hosttrace_test.zig");
    _ = @import("capi_task_test.zig");
    _ = @import("capi_pure_test.zig");
    _ = @import("capi_debug_test.zig");
    _ = @import("capi_scratch_test.zig");
    _ = @import("capi_hostrec_test.zig");
    _ = @import("capi_hostreplay_test.zig");
    _ = @import("capi_history_test.zig");
    _ = @import("capi_corpus_test.zig");
    _ = debug_tcp;
    if (hostcall_asm) _ = @import("asm/offsets_x64.zig");
}
