//! Tier-0 interpreter — executes register bytecode (`bytecode.zig`).
//!
//! This is the **correctness oracle** for the whole engine: the IR-interpreter
//! (tier-1a) and native codegen (tier-1b) are validated by differential testing
//! *against* this tier (docs/design/00-architecture.md §Testing strategy). So it
//! is written for clarity and obvious-correctness, not speed: a plain
//! `while (true) switch (op)` dispatch loop.
//!
//! Phase 0 proved that guaranteed tail calls (`@call(.always_tail)`) work on the
//! pinned toolchain (LLVM backend), which is the *threaded-dispatch* speed-up we
//! can graft onto this loop later if tier-0 dispatch ever shows up in a profile.
//! It deliberately does not here — tier-0 is the slow, always-correct tier, and
//! a switch is easier to read, extend, and trust as the oracle.
//!
//! The interpreter is built up across the Phase 3 increments. Opcodes whose
//! runtime support has not landed yet return `error.Unimplemented` rather than
//! silently misbehaving.

const std = @import("std");
const builtin = @import("builtin");
const bytecode = @import("bytecode.zig");
const arith = @import("arith.zig");
const fmath = @import("fmath.zig");
const value = @import("value.zig");
const regwindow = @import("regwindow.zig");
const gc = @import("gc.zig");
const object = @import("object.zig");
const string = @import("string.zig");
const table = @import("table.zig");
const array = @import("array.zig");
const function = @import("function.zig");
const coroutine = @import("coroutine.zig");
const trace = @import("trace.zig");
const trace_exec = @import("trace_exec.zig");
const trace_exit_attach = @import("trace_exit_attach.zig");
const jitdbg = @import("jitdbg.zig");
const table_runtime = @import("table_runtime.zig");
const nativegen = @import("nativegen.zig");
const irinterp = @import("irinterp.zig");
const execlog = @import("execlog.zig");
const compiler = @import("compiler.zig");
const io = @import("io.zig");
const system = @import("system.zig");
const pkg_map = @import("pkg_map.zig");
const effectlog = @import("effectlog.zig");
const hostrec = @import("hostrec.zig");
const effectser = @import("effectser.zig");
const bc_names = @import("bc_names.zig");
const ast = @import("ast.zig");
const stdmath = @import("stdlib/math.zig");
const stdtable = @import("stdlib/table.zig");
const stdjson = @import("stdlib/json.zig");
const native_act = @import("native_act.zig");
const stdbase = @import("stdlib/base.zig");
const stdbasic = @import("stdlib/basic.zig");
const stdstring = @import("stdlib/string.zig");
const stderrors = @import("stdlib/errors.zig");
const stddebug = @import("stdlib/debug.zig");
const stdload = @import("stdlib/load.zig");
const stdpackage = @import("stdlib/package.zig");
const stdio = @import("stdlib/io.zig");
const stdos = @import("stdlib/os.zig");
const stdproc = @import("stdlib/proc.zig");
const stdcoroutine = @import("stdlib/coroutine.zig");
const stdaio = @import("stdlib/aio.zig");
const File = @import("file.zig").File;
const unicode_case = @import("gen/unicode_case.zig");
const Value = value.Value;
const Proto = bytecode.Proto;
const Instr = bytecode.Instr;
const Closure = function.Closure;
const RegWindow = regwindow.RegWindow;
const FrameRecord = @import("trace_snapshot.zig").FrameRecord;

/// Doc 76 §5: what a store into a frozen table raises (Luau's words), from an
/// instruction (`Error.ReadonlyTable`) or a library function.
pub const readonly_message = "attempt to modify a readonly table";

/// Runtime errors surfaced to the host. A superset of `arith.Error` so pure
/// numeric ops coerce in with a bare `try`.
pub const Error = error{
    /// Operand had the wrong type for an operation (e.g. `nil + 1`).
    TypeError,
    /// Integer `//` or `%` by zero.
    DivisionByZero,
    /// An opcode whose runtime support has not been implemented yet.
    Unimplemented,
    /// Call/register stack exhausted, or tier-0's native-recursion guard tripped.
    StackOverflow,
    /// A fresh top-level `run`/`start` was entered on a VM whose call stack is not
    /// empty (`depth != 0`) — a **dirty** entry. `run`/`start` allocate and push a
    /// fresh top-level frame; they never continue a live stack (suspension resume
    /// goes through `exec()`, not `start()`). So a non-empty stack at entry is caller
    /// misuse: a suspended or faulted VM re-driven through the wrong door. Rejected
    /// fail-closed BEFORE any epoch mutation (doc 17, H-3 / 9-A(ii)) so the dirty
    /// entry can't corrupt the resumable epoch. Release-enforced (an assert would
    /// vanish under ReleaseFast).
    DirtyTopLevelEntry,
    /// A native (host) function failed with an error outside the known set.
    HostError,
    /// Replay consumed the whole effect log but the program asked for another
    /// effect — the log is too short for this run (it diverged, or is truncated).
    EffectLogExhausted,
    /// Replay's next logged effect is a different kind than the program just
    /// requested — the recording doesn't match this program/run.
    EffectKindMismatch,
    /// A `clock`-kind effect ran (in `off`/`record` mode) but no `Vm.clock`
    /// was injected by the embedder. The interpreter holds no platform clock of
    /// its own — the host that constructs the VM must supply one (`main.zig` on
    /// native, the JS host on wasm, a fake in tests). Replay needs none.
    ClockUnavailable,
    /// Allocation failure (register stack, future heap).
    OutOfMemory,
    /// A mahina program raised a VALUE via `error(obj)`/`assert` (or a runtime fault
    /// re-raised through a protected boundary). The value itself rides
    /// `Vm.pending_error`; this Zig tag is only the unwinding signal. Caught by
    /// `pcall`/`xpcall`, which read+clear `pending_error`.
    LuaError,
    /// An `__index`/`__newindex` table chain exceeded `max_metatable_chain` hops
    /// — almost certainly a metatable cycle (`setmetatable(t, {__index=t})` and
    /// kin). Surfaced as a located runtime fault rather than hanging the VM.
    MetatableChainLoop,
    /// A numeric `for` whose step is zero (`0` or `±0.0`). Raised by
    /// `for_prep` before the loop runs, as Lua 5.4's `forprep` does; without
    /// it the loop never ends.
    ForStepZero,
    /// Doc 76 §3.3: `global x = v` (a `def_global`) found `x` already set, as
    /// Lua 5.5's `ERRNNIL` does.
    GlobalDefined,
    /// Doc 76 §6: a `tbc` found a value that is not nil, false, or a value
    /// with a `__close` metamethod.
    NonClosable,
    /// Doc 76 §5: a store into a table `table.freeze` froze, as Luau's
    /// `luaG_readonlyerror`.
    ReadonlyTable,
    /// Replay's recorded `unicode_version` effect (S-C) names a Unicode version
    /// that differs from the one this binary's case table was compiled against.
    /// `upper`/`lower` would map differently, breaking byte-identical replay, so
    /// the run refuses rather than silently diverging. Fatal like
    /// `EffectKindMismatch` — NOT a catchable `LuaError`.
    UnicodeVersionMismatch,
    /// Doc 65 §4.5: a `record`-mode effect log would grow past
    /// `Vm.effect_log_limit`. Fatal: a recording never drops an input, and
    /// letting a program catch this would make it observe the cap.
    EffectLogLimit,
    /// Doc 65 §4.4: the recording was made under the other `io` error mode,
    /// so the same logged results would be observed differently. Fatal like
    /// `UnicodeVersionMismatch`.
    IoErrorModeMismatch,
    /// Doc 92 §5.5 (L1): replay was started with a `PackageMap` installed on
    /// the VM that differs from the effect log's recorded `pkg_map`.
    PackageMapMismatch,
    /// Doc 75 §5: a `proc.run` that no recording could replay (stdio the
    /// program inherits) was called while recording or replaying. Fatal: a
    /// recording never holds what it cannot replay, and a program that
    /// caught this would behave differently with and without one.
    ProcNotRecordable,
    /// Doc 65 §7: `os.exit` ended the program, with `Vm.exit_status`. Not
    /// an error but an unwind no `pcall` may stop; the host that ran the
    /// program turns it into its own ending (the CLI's process status, the
    /// C API's `MH_EXIT`).
    Exit,
    /// Doc 75 §4: Ctrl-C reached a running line (`Heap.requestInterrupt`).
    /// An unwind no `pcall` may stop; the REPL reports it and goes on.
    Interrupted,
    /// Doc 86 §5.5: a debug session ended the program (its client sent
    /// `terminate` or `disconnect`). Like `Exit`, an unwind no `pcall` may
    /// stop, and `run` leaves the VM idle and reusable.
    DebugTerminated,
    /// Doc 86 §3.1: a debug session's scratch VM, replaying history, is
    /// being dropped from inside its own stop (the client went further
    /// back, or forward to the frontier). An unwind no `pcall` may stop,
    /// which ends the scratch VM's `exec`; nothing resumes it.
    DebugRewind,
    /// Doc 86 §9.6: a call into guest code (a metamethod an embedder's
    /// table get or set reached) while `Vm.host_flags.guest_calls_refused` holds, that
    /// is, inside an `MH_FN_PURE` host function, which must be a leaf. It is
    /// raised before any frame is pushed and only ever reaches the C API
    /// entry the host function called, which returns `MH_ERR_API`; no guest
    /// frame lies between, so no `pcall` could see it.
    GuestCallRefused,
};

/// Fixed VM register/call stack: every frame's register window is a slice of
/// this one buffer. It is allocated once and **never reallocated**, so a slice
/// handed to one frame stays valid while a nested call runs above it. 64Ki
/// `Value` slots = 1 MiB.
pub const stack_slots: usize = regwindow.stack_slots;
/// Doc 76 §6.5 (D10): register slots reserved exclusively for error unwinding
/// and `xpcall` message handlers so they have room even when normal execution
/// filled `stack_slots`. Kept a multiple of 64 to match `gc_keep`/`tagMask`.
pub const error_stack_slack: usize = regwindow.error_stack_slack;
pub const total_stack_slots: usize = regwindow.total_stack_slots;
/// Doc 76 §6.5: register cap while running error `__close` and `xpcall`
/// handlers (`total_stack_slots - 1`). Reserving the last slot ensures every
/// frame (normal or slack) keeps `slot + 1 <= total_stack_slots`, so
/// `closeUnwound` can always seat the single error value without overflowing
/// the slab.
pub const error_reg_limit: usize = total_stack_slots - 1;

/// Maximum call depth for the tier-0 interpreter. `exec` runs on an explicit
/// `Vm.frames` call-stack array of this fixed size (no host-stack recursion per
/// Lua call), so this bounds how deep a Lua program may recurse before we report
/// `StackOverflow` — `pushFrame` is the single guard. Tier-0 is the correctness
/// oracle, not the deep-recursion tier.
pub const max_call_depth: u32 = 200;
/// Doc 76 §6.5 (D9): Lua frame depth slack granted only while unwinding an
/// error (`__close` handlers) or running an `xpcall` message handler.
pub const error_depth_slack: u32 = 20;
pub const max_error_call_depth: u32 = max_call_depth + error_depth_slack;

/// Maximum nesting of native→VM reentry (`callValue`). Each level is a native
/// (e.g. `pcall`/`table.sort`/`gsub`) that calls back into the dispatch loop on
/// the **Zig host stack** — distinct from `max_call_depth`, which bounds the Lua
/// frame stack. A `pcall(pcall(pcall(…)))` chain or a comparator that recurses
/// through `table.sort` grows this; the cap turns host-stack exhaustion into a
/// clean `StackOverflow` instead of a crash.
pub const max_native_reentry: u16 = 200;

/// Most results one host fn call may return (its `max_results`), also when the
/// caller wants all of them (`return host()`). Bounding it lets each active
/// host call hold a private range of `Vm.host_out`. Host calls nest at most
/// `max_native_reentry + 1` deep (each nested one runs under a `callValue`), so
/// `host_out_slots` is enough for the deepest possible nesting.
pub const max_host_results: usize = 256;
const host_out_slots: usize = (@as(usize, max_native_reentry) + 1) * max_host_results;

/// Which nondeterministic input a native represents (record/replay boundary), or
/// null for a pure host call. Defined on `function` (the `Native` carrier) to keep
/// it cycle-free; re-exported here because effects are an interpreter concept.
pub const EffectKind = function.EffectKind;

/// One recorded nondeterministic input and the ordered log of them
/// (`effectlog.zig`). The log is consumed in call order on replay (the kind +
/// result fully describe each entry).
pub const Effect = effectlog.Effect;
pub const HostResult = effectlog.HostResult;
pub const EffectLog = effectlog.EffectLog;

/// Doc 65 §4.5: the default cap on a recording's encoded effect log.
pub const default_effect_log_limit: usize = 1 << 20;

/// Record / replay / off — the effect-log mode. `off` (default) is the
/// pre-F2d behaviour: every native runs normally and nothing is logged.
pub const EffectMode = enum { off, record, replay };

/// An embedder-supplied wall/monotonic clock. The interpreter carries **no**
/// platform clock of its own — `clock()` reads its value through here, so the
/// VM core stays free of any host/OS dependency (this is what lets it compile to
/// `wasm32-freestanding`, where there is no clock syscall). The host that
/// constructs the VM injects one: `main.zig` supplies the Linux monotonic clock,
/// the wasm host imports `performance.now()`, tests supply a deterministic
/// counter. `Vm.setClockSource` reads it once to fix the VM's zero; after that
/// `record`/`off` call `nowNs` and `replay` never does (it feeds the log back).
/// `ctx` is an opaque pointer to whatever state the source needs.
pub const ClockSource = struct {
    ctx: *anyopaque,
    nowNs: *const fn (ctx: *anyopaque) i64,
};

/// A VM's clock: the source, and its reading when the VM got it. `os.clock`
/// counts from that reading, so a program sees time since its VM started
/// (near 0 at first, as in Lua) rather than the host clock's own start, which
/// is boot time on Linux.
pub const Clock = struct {
    source: ClockSource,
    epoch_ns: i64,

    fn sinceEpochNs(self: Clock) i64 {
        return self.source.nowNs(self.source.ctx) -% self.epoch_ns;
    }
};

/// An embedder-supplied source of one nondeterministic seed for `random()`.
/// Mirrors `ClockSource`: the VM holds no entropy of its own, so the host injects
/// one (`main.zig` reads OS entropy, the wasm host imports `crypto.getRandomValues`,
/// tests supply a fixed seed). Consulted once per run — lazily, on the first
/// `random()` call — in `off`/`record`; `replay` reads the seed from the log.
/// With none injected `random()` starts from `default_random_seed` (doc 65 Q4).
pub const RandomSeedSource = struct {
    ctx: *anyopaque,
    seed: *const fn (ctx: *anyopaque) u64,
};

/// Doc 73 §7.5: how the host waits for its operations. The task library
/// calls it (`task.host_wait`) when every task waits and some wait on the
/// host; it returns once the host has settled what it could, so the
/// library looks again. Null: the host has no way to wait there.
pub const HostWait = struct {
    ctx: *anyopaque,
    wait: *const fn (ctx: *anyopaque, vm: *Vm) anyerror!void,
};

/// The seed `math.random` starts from when the host supplies no entropy (doc 65
/// Q4): an embedded VM is deterministic unless the host opts in.
pub const default_random_seed: u64 = 0x6d61_6869_6e61_0001;

/// The host system seam (doc 65 §5): files, stdin, the environment and the
/// wall clock. Defined in `system.zig`; re-exported because hosts name it here.
pub const HostSystem = system.HostSystem;

/// The built-in-native registry descriptor and the module-constant descriptor now
/// live in `function.zig` (the dependency-light home alongside `NativeFn`/
/// `EffectKind`), so a stdlib module can declare its own slices without importing
/// `interp`. Re-exported here because `base_natives`, `defineNative`, and the
/// keyframe restorer (`keyframeser.interp.BaseNative`) reference them by this name.
pub const BaseNative = function.BaseNative;
pub const ModuleConst = function.ModuleConst;

/// The single source of truth for built-in natives. `installBaseLib` installs
/// every entry into a fresh VM's globals, and the keyframe restorer
/// (`keyframeser.zig`) looks a serialized native up here by name to rebind it —
/// so a native added here is automatically both installable and restorable, and
/// the two paths can never diverge. The serialized form of a `Native` is just its
/// name (`keyframeser.toSchemaHeapObject`), which is meaningful only against this
/// registry. The `effect` tag is likewise sourced here (install + restore both
/// read it), so what counts as an effect is defined in exactly one place.
///
/// The interpreter owns only `core_natives` (host effects + the minimal bench
/// stdlib); each standalone stdlib **library** declares its own slice and is
/// concatenated in here, so library code never piles into the interpreter core.
/// To add a library: append `<lib>.natives` below (and `<lib>.constants` to
/// `base_constants`).
/// The value of the bare global `_VERSION`. A fixed, deterministic string (it is
/// observable program output, so it must never derive from a runtime/host source).
pub const mahina_version = "mahina 0.0.0";

pub const base_natives = core_natives ++ stdmath.natives ++ stdtable.natives ++
    stdbase.natives ++ stdbasic.natives ++ stdstring.natives ++ stderrors.natives ++
    stddebug.natives ++ stdload.natives ++ stdpackage.natives ++ stdio.natives ++ stdos.natives ++
    stdproc.natives ++ stdcoroutine.natives ++ stdaio.natives ++ stdjson.natives;

comptime {
    // `pure ⇒ !effect` (doc 17, H-4 / 9-A(i)). `pure` and `effect` are independent
    // nullable fields (`function.zig`), and a JIT `recCall` inlines a `pure` builtin
    // as a leaf op — so a builtin that set BOTH would inline a host effect past the
    // `.host_barrier`, silently committing it on-trace. Enforce the invariant
    // structurally over the whole static registry (covers `manual` entries, which
    // carry the fields even without an install slot) — this catches it at compile
    // time, not one install-site assert `manual`/restore/package paths would bypass.
    for (base_natives) |bn| {
        if (bn.recorded != null and bn.effect != null)
            @compileError("builtin '" ++ bn.name ++ "' sets both `pure` and `effect`; pure ⇒ !effect must hold (doc 17 H-4)");
        // Doc 70: a fast path skips the record/replay boundary.
        if (bn.fast != null and bn.effect != null)
            @compileError("builtin '" ++ bn.name ++ "' sets both `fast` and `effect`; an effect has no tier-0 fast path (doc 70)");
    }
    // Every `Vm.lib_natives` slot is one ungrouped row's, which every VM
    // with the base library installs (`installBaseLib`).
    @setEvalBranchQuota(20_000);
    for (@typeInfo(function.LibNative).@"enum".field_names) |slot_name| {
        var rows: usize = 0;
        for (base_natives) |bn| if (bn.slot) |s| if (std.mem.eql(u8, @tagName(s), slot_name)) {
            if (bn.groups != system.Groups.none or bn.aio or bn.bound != 0)
                @compileError("library native '" ++ bn.name ++ "' must be ungrouped and unbound");
            rows += 1;
        };
        if (rows != 1) @compileError("Vm.lib_natives slot '" ++ slot_name ++ "' needs exactly one registry row");
    }
}

/// Each `base_natives` row's `Native`, built at compile time with every
/// registry-derived field (its call protocol included, doc 70), so
/// installing a native copies one template. A registry row is never a
/// host function.
const base_templates = blk: {
    var t: [base_natives.len]function.Native = undefined;
    for (base_natives, &t) |bn, *n| n.* = .{
        .header = object.GcHeader.init(.native),
        .func = bn.func,
        .name = bn.name,
        .effect = bn.effect,
        .multi = bn.multi,
        .recorded = bn.recorded,
        .protocol = function.Native.protocolOf(false, bn.effect != null, bn.fast, bn.multi != null),
        .itern = bn.itern,
    };
    break :blk t;
};

/// Registry row `name`'s template, for a library that makes its own natives
/// (a `manual` row, such as `coroutine.wrap`'s function, `Heap.newBoundNative`).
pub fn templateOf(comptime name: []const u8) *const function.Native {
    const i = comptime blk: {
        for (base_natives, 0..) |bn, i| if (std.mem.eql(u8, bn.name, name)) break :blk i;
        @compileError("no registry native '" ++ name ++ "'");
    };
    return &base_templates[i];
}

/// The interpreter's own natives. `print` is pure output; `clock` is the first
/// nondeterministic input.
const core_natives = [_]BaseNative{
    .{ .name = "print", .func = &nativePrint, .multi = function.noResults(&nativePrint) },
    // `warn` is a pure host output to stderr (no effect, like `print`); the `@on`/
    // `@off` control state lives in `Vm.warn_enabled`.
    .{ .name = "warn", .func = &nativeWarn, .multi = function.noResults(&nativeWarn) },
    // `os.clock` (float seconds) + `os.nsclock` (int nanoseconds, a mahina extension)
    // share the `.clock` effect. `.name` stays bare (`clock`/`nsclock`) — the
    // serialized keyframe identity; `.module`/`.field` only drive table install,
    // exactly as `math.random` did. This drops the flat `clock` global and makes
    // `os` a known builtin via `builtin_global_names` (`bn.module orelse bn.name`).
    .{ .name = "clock", .func = &nativeClock, .effect = .clock, .module = "os", .field = "clock", .groups = .{ .clock = true } },
    .{ .name = "nsclock", .func = &nativeNsClock, .effect = .clock, .module = "os", .field = "nsclock", .groups = .{ .clock = true } },
    // `random`/`randomseed` carry no `effect`: the call itself isn't the boundary —
    // the *seed* is (acquired once, inside the native, as `.random_seed`). So the
    // dispatch calls them directly; the seed goes through record/replay internally.
    // Installed into the `math` table (Lua-shaped namespacing); the `.name` stays
    // bare — it is the serialized keyframe identity, the module/field only drive
    // table install. Both are Vm-touching natives, so they live here, not in the
    // pure `stdlib/math.zig`.
    .{ .name = "random", .func = &nativeRandom, .module = "math", .field = "random" },
    .{ .name = "randomseed", .func = &nativeRandomseed, .module = "math", .field = "randomseed" },
    // `os.getenv` — `clock`-style (the call site is the boundary); the result is
    // a heap string or nil, so the effect log carries inline bytes. The program's
    // arguments are the load-time `arg` table (doc 65 Q3: no `argc`/`argv`).
    .{ .name = "getenv", .func = &nativeGetenv, .effect = .getenv, .module = "os", .field = "getenv", .groups = .{ .env = true } },
    // Doc 73 §7.5: the task library's own (`Vm.loadTaskLib`), no global.
    .{ .name = "task.host_wait", .func = &nativeHostWait, .manual = true },
    // (`io.write`/`io.flush` moved to `stdlib/io.zig` with the rest of `io`,
    // keeping their serialized names; `tonumber` and `string.format` to
    // `stdlib/basic.zig` and `stdlib/string.zig`.)
};

/// Built-in module constants (non-heap `Value` fields like `math.pi`). Like
/// `base_natives`, each library contributes its own `constants` slice.
pub const base_constants = stdmath.constants;

/// The top-level global names `installBaseLib` seeds, derived from the single
/// `base_natives` registry plus the host-populated `arg` table. The compiler's
/// unknown-global lint treats these as defined so it never warns about
/// `print`/`string`/`io`. A module native contributes its *module* name (the bare
/// global a program references — `string`, not `string.format`); duplicates from
/// sibling module fields are collapsed. Deriving from `base_natives` keeps the two
/// in lockstep — add a native and its top-level name is known here.
pub const builtin_global_names = blk: {
    @setEvalBranchQuota(10_000);
    var tmp: [base_natives.len + 3][]const u8 = undefined;
    var n: usize = 0;
    outer: for (base_natives) |bn| {
        // `manual` natives have no global/module slot (restore-only — e.g. the
        // default `package.searchers`), so they contribute no known global name.
        if (bn.manual) continue;
        const top = bn.module orelse bn.name;
        for (tmp[0..n]) |existing| {
            if (std.mem.eql(u8, existing, top)) continue :outer;
        }
        tmp[n] = top;
        n += 1;
    }
    // `arg` is a host-populated table (the CLI fills it from process args), not a
    // native — but programs reference it, so the lint must know it.
    tmp[n] = "arg";
    n += 1;
    // `_VERSION` is a bare global string (seeded in `installBaseLib`), not a
    // native; programs reference it, so the lint must know it too.
    tmp[n] = "_VERSION";
    n += 1;
    // `_G` is the global environment table (seeded in `installBaseLib` as a
    // self-reference); programs reference it for reflection, so the lint knows it.
    tmp[n] = "_G";
    n += 1;
    var names: [n][]const u8 = undefined;
    for (&names, 0..) |*slot, i| slot.* = tmp[i];
    break :blk names;
};

/// Result of running one frame: the `count` return values live at
/// `regs[reg .. reg + count]` of that frame's window (i.e. `stack[base + reg]`).
/// Packed into one 64-bit word so `opRet` publishes it with a single 8-byte
/// store (zero store-forwarding stall) while allowing result counts up to
/// `total_stack_slots`.
pub const FrameResult = packed struct(u64) { reg: u32, count: u32 };

/// Doc 21 Phase A: the top-level result span published at a genuine finish.
/// `stack_top` is the (possibly B-6-raised) value the description is valid
/// for — capture rejects the cut if the live `stack_top` no longer matches.
pub const FinalCut = struct { result_base: u32, result_count: u32, stack_top: u32 };

/// An open upvalue: a cell still pointing at the live stack slot `index`. Tracked
/// so that two closures capturing the same variable share one cell, and so the
/// cell can be *closed* (detached) when its slot is about to be freed. Public so
/// the keyframe restorer (`keyframeser.zig`) can rebuild the open-upvalue list.
pub const OpenUpvalue = struct { index: usize, cell: *function.Upvalue };

// Doc 61 §6: word-level helpers over the collector's keep-set (`Vm.gc_keep`).
comptime {
    std.debug.assert(stack_slots < error_reg_limit);
    std.debug.assert(error_reg_limit < total_stack_slots);
    std.debug.assert(total_stack_slots % 64 == 0);
}

/// The low `n` bits of a word (all of it for `n >= 64`).
fn lowBits(n: usize) u64 {
    return if (n >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(n)) - 1;
}

/// Bits `[lo, hi)` within word `wi`.
fn rangeWord(wi: usize, lo: usize, hi: usize) u64 {
    const w_lo = wi * 64;
    return lowBits(hi -| w_lo) & ~lowBits(lo -| w_lo);
}

fn setBitRange(bits: []u64, lo: usize, hi: usize) void {
    if (lo >= hi) return;
    for (lo / 64..(hi - 1) / 64 + 1) |wi| bits[wi] |= rangeWord(wi, lo, hi);
}

fn clearBitRange(bits: []u64, lo: usize, hi: usize) void {
    if (lo >= hi) return;
    for (lo / 64..(hi - 1) / 64 + 1) |wi| bits[wi] &= ~rangeWord(wi, lo, hi);
}

/// OR the first `n` bits of `row` into `bits`, starting at bit `at`.
fn orBitsAt(bits: []u64, at: usize, row: []const u64, n: usize) void {
    var wi: usize = 0;
    while (wi * 64 < n) : (wi += 1) {
        const w = row[wi] & lowBits(n - wi * 64);
        if (w == 0) continue;
        const bit = at + wi * 64;
        const sh: u6 = @intCast(bit % 64);
        bits[bit / 64] |= w << sh;
        if (sh != 0) {
            const spill = w >> @intCast(@as(u7, 64) - sh);
            if (spill != 0) bits[bit / 64 + 1] |= spill;
        }
    }
}

/// One active call frame in the **explicit** VM call stack. Tier-0 no longer
/// recurses on the host stack; instead `exec` runs an iterative loop over a
/// `frames[0..depth]` array, each entry carrying everything needed to (a) run the
/// frame, (b) return its results into its parent, and (c) be **captured and
/// resumed mid-execution** (the keyframe records `pc`/`base`/return-wiring per
/// frame). Windows stack contiguously upward: `frames[i+1].base == frames[i].base
/// + frames[i].closure.proto.num_registers`.
/// Doc 68 §4.3: what a frame's return means for its parent. `.none` is the
/// ordinary result wiring through `ret_dest`/`ret_count`. `.finish_op` is a
/// metamethod's frame (doc 68 P2, `Vm.pushMetaFrame`); `.native_resume`
/// waits for resumable natives (§5).
pub const Cont = enum(u2) {
    none,
    /// Finish the parent's in-flight instruction with this frame's results
    /// (a metamethod's continuation, `luaV_finishOp`-style).
    finish_op,
    /// Step the parent native activation with this frame's results.
    native_resume,
};

/// Doc 68 §4.1/§4.3: the activation's kind and its continuation, one byte so
/// `CallFrame` keeps its stride. Every push writes the zero default: the Zig
/// funnel through the struct literal, the inline native push and the `.S`
/// host-call frame write with a byte store, so a reused slot never keeps an
/// old continuation.
pub const FrameCtl = packed struct(u8) {
    /// A native activation (doc 68 §5) rather than a Lua frame. None exist yet.
    native: bool = false,
    cont: Cont = .none,
    /// Which half of a fused `get_index2`/`set_index2` a `.finish_op`
    /// continuation is finishing (doc 68 §6).
    phase: u1 = 0,
    protect: Protect = .none,
    _pad: u2 = 0,
};

/// Doc 68 §5: the frame is the function a `pcall`/`xpcall` protects,
/// LuaJIT's `FRAME_PCALL`. `pcall` itself has no frame: it pre-wrote `true`
/// into its callee slot and wired the frame's results to land just above
/// it (`ret_dest` = that slot + 1), so a return is an ordinary one. Only an
/// error looks at the tag (`Vm.catchProtected`), which writes `false` there
/// instead; `xpcall`'s handler waits in the result slot at `ret_dest`.
pub const Protect = enum(u2) {
    none,
    pcall,
    xpcall,

    /// How far the protected function's slot sits above `pcall`'s callee
    /// slot: past `f` for `pcall`, past `f, handler` for `xpcall`.
    pub fn shift(self: Protect) usize {
        return @backingInt(self);
    }
};

/// The signal `pcall`/`xpcall` return for a Lua function, after checking
/// their arguments: the caller pushes the protected frame in their place.
pub fn protectSignal(e: anyerror) ?Protect {
    if (e == error.ActivatePcall) return .pcall;
    if (e == error.ActivateXpcall) return .xpcall;
    return null;
}

/// What a native that checked its arguments asks the `.call` it was called
/// by to do in its place (`Vm.opEntry`): a protected call (doc 68 §5), a
/// coroutine switch (doc 73): `resume`, `yield`, or the call of a
/// `coroutine.wrap` function, a resume of its bound coroutine; or the
/// activation of a resumable native that needs a Lua call (doc 68 §5.1).
const EntryKind = enum(u8) {
    pcall,
    xpcall,
    co_resume,
    co_yield,
    co_wrap,
    native_act,
};

fn entrySignal(e: anyerror) ?EntryKind {
    if (e == error.ActivatePcall) return .pcall;
    if (e == error.ActivateXpcall) return .xpcall;
    if (e == error.ActivateResume) return .co_resume;
    if (e == error.ActivateYield) return .co_yield;
    if (e == error.ActivateWrap) return .co_wrap;
    if (e == error.ActivateNative) return .native_act;
    return null;
}

comptime {
    // Doc 68: the inline native push and the `.S` host-call frame write clear
    // `in_flight` and `ctl` with one 16-bit store at `in_flight`.
    std.debug.assert(@offsetOf(CallFrame, "ctl") == @offsetOf(CallFrame, "in_flight") + 1);
    std.debug.assert(@sizeOf(bool) == 1 and @sizeOf(FrameCtl) == 1);
}

pub const CallFrame = struct {
    /// The closure executing in this frame (its proto = code/constants/upvalues).
    closure: *const Closure,
    /// Transient activation identity for JIT-tiering state. Assigned exactly once
    /// at the physical frame-push choke point; traces never read or mutate it in
    /// A-iii. Keyframes deliberately omit it and restore re-keys live frames.
    call_seq: u64,
    /// Register-window start: this frame's registers are `stack[base .. base+nreg]`.
    base: usize,
    /// Resumable cursor: index of the next instruction in `closure.proto.code`.
    pc: usize = 0,
    /// Where this frame's results land in its **parent's** window, as a
    /// caller-relative register (the call instruction's `a`). Unused for the
    /// bottom frame (no parent — `run` consumes its `FrameResult` directly).
    /// A `.finish_op` frame (doc 68 P2) has no return wiring: `finishOp`
    /// places its result, and this is the continuation's payload instead, a
    /// `close`'s cursor (`closeStep`).
    ret_dest: u16 = 0,
    /// How many results the parent wants (the call instruction's `c`). Unused for
    /// the bottom frame (`all_results = 65535`).
    ret_count: u16 = 0,
    /// In a `.finish_op` frame, the span of a `return f()` its `ret_close`
    /// keeps (`closeStep`), widened to `u32` so returns past 65,535 inside error
    /// slack do not wrap. Fills the 4-byte alignment gap before `varargs_base`.
    close_span: u32 = 0,
    /// Varargs cursor: absolute stack index of this frame's first `...` value.
    /// The extra arguments (beyond `proto.num_params`) are left in the *caller's*
    /// window by the `.call` layout and never relocated — the shared `stack` is a
    /// fixed slab, so this region is stable and GC-rooted for the frame's lifetime.
    /// Only meaningful when `varargs_count > 0`.
    varargs_base: usize = 0,
    /// Number of `...` values for this frame (`nargs - num_params`, clamped at 0).
    /// Zero for non-vararg callees and vararg callees called with no extra args.
    varargs_count: usize = 0,
    /// Doc 44 D9 (S4): the frame's cached doc-20 fetch image — one `codeFor`
    /// hash per (frame, image generation) instead of one per push/pop boundary
    /// crossing (`opRet`'s per-pop hash was 1.4% of recursive-fib inside
    /// `getIndex` alone). Gen `CODE_CACHE_GEN_INVALID` = invalid; gen 0 is a
    /// REAL generation and an empty image is a cacheable value, so neither
    /// doubles as the validity bit. Push-time defaults are the invalidation (a
    /// full struct-literal reassignment covers frame-slot reuse and keyframe
    /// restore, which recreates frames through `pushFrameVararg`). Transient —
    /// keyframes omit it, exactly like `call_seq`.
    ///
    /// Doc 54 P0: the validity encoding is a plain-u64 sentinel, not `?u64` —
    /// the inline native push (which replicates this struct literal's
    /// invalidation as one qword store of `-1`) cannot encode an optional's
    /// unspecified layout. `cachedCodeFor` refuses to hit OR fill when the
    /// registry gen itself equals the sentinel (a 2⁶⁴-bump wrap), so a stale
    /// sentinel-gen frame can never false-hit — fail closed, no panic needed.
    code_cache: []const Instr = &.{},
    code_cache_gen: u64 = CODE_CACHE_GEN_INVALID,
    /// Doc 61 §4.2: this frame is inside instruction `pc`, which is running
    /// other code: a native it called, a re-entry (`callValue`) for a
    /// native's callback or a native metamethod, or (doc 68 P2) a Lua
    /// metamethod in the `.finish_op` frame above it. Without it a
    /// non-innermost frame is suspended at a Lua `.call`, with `pc` one past
    /// it. Set on entry, restored to the previous value on success (a
    /// `.finish_op` frame's return clears it), and left set on error, where
    /// the frame is retained until a catcher discards it (it restores the
    /// one surviving frame, `frames[entry_depth - 1]`). Every push
    /// initialises it false: this default, the native inline push and the
    /// `.S` host-call frame write. Never serialized: keyframes refuse
    /// capture while a frame has it set, except under a `.finish_op` frame,
    /// from which restore re-derives it.
    in_flight: bool = false,
    /// Doc 61 §5 (B): the dynamic end of a multret consumer's argument span,
    /// window-relative and clamped to `num_registers`. Written by the `.call`
    /// opcode with `b = all_results` before anything in it can fail, and read
    /// only while the frame is in flight at that `.call`, so no push needs to
    /// initialise it. The registers in `[multret_top, num_registers)` were
    /// not written by the producer and are masked out. Transient, like
    /// `in_flight`.
    multret_top: u16 = 0,
    /// Doc 68: kind, continuation and protection.
    ctl: FrameCtl = .{},
    /// Doc 86 §5.3: the pc of the last prologue this frame ran while a debug
    /// session was attached, or `no_visit`. Where a line visit begins is
    /// decided from it (`debug.session.visitStarts`), so it must be exact in
    /// the live VM and in a VM restored from a keyframe: keyframes carry it.
    /// Written only in `.full` dispatch under `Vm.debug`, which holds the JIT
    /// suspended, so the native inline push never needs to: a session
    /// attaches to an idle VM, and every frame it sees is pushed through the
    /// struct literal, which sets `no_visit`.
    visit_pc: u32 = no_visit,

    pub const no_visit: u32 = std.math.maxInt(u32);
};

/// Doc 54 P0: `CallFrame.code_cache_gen`'s "no cached image" sentinel. All-ones
/// so the emitted inline push invalidates with a single sign-extended
/// `mov qword [frame+gen], -1`.
pub const CODE_CACHE_GEN_INVALID: u64 = std.math.maxInt(u64);

/// The outcome of an `exec` run: either the bottom frame returned (carrying the
/// top-level `FrameResult`), or a mid-execution suspend point was hit (all VM
/// state left intact and capturable). `suspended` is only ever returned when
/// `suspend_ctl` is armed (a test / future debugger hook); `run` leaves it null.
pub const ExecOutcome = union(enum) { finished: FrameResult, suspended };

/// Dispatch mode for the two `execImpl` instantiations (T3 hook-elision).
/// `.fast` compiles out the off-by-default per-instruction prologue hooks
/// (line-record, suspend check, recording mirror); `.full` keeps them. Both keep
/// the GC safepoint and `safepoint_seq` increment — those are load-bearing for
/// replay determinism and never elided. The opcode bodies are one source of
/// truth shared by both instantiations, so the modes cannot diverge.
const ExecMode = enum { fast, full };

/// Internal result of one `execImpl` invocation. Extends `ExecOutcome` with
/// `switch_mode`, the request to re-enter under the other `ExecMode` (recording
/// just armed → need `.full`; or every hook cleared → drop to `.fast`). The
/// `exec` wrapper consumes `switch_mode`; it never escapes to a real caller.
const ExecStep = union(enum) { finished: FrameResult, suspended, switch_mode, yielded };

/// Where a dispatch loop stopped (`execLoop`). `yielded`: the coroutine a
/// Zig resume runs (`Vm.resumeSync`) yielded; no other entry sees it.
const ExecStop = union(enum) { finished: FrameResult, suspended, yielded };

/// Scratch for building one error message on the fault path: a bump allocator
/// over a stack buffer, falling back to an arena over `gpa` past it (a deep
/// backtrace). A caught fault in a loop pays this per fault. An arena alone is
/// std's atomic, thread-safe one, and went back to `gpa` whenever a message
/// outgrew its first node: a 16-byte chunk name cost ~1100 instructions per
/// fault (`bench/stdlib/pcall_faults.lua`, 2026-10-26). Initialised in place,
/// since `first` points at `arena`.
const MsgScratch = struct {
    buf: [2048]u8,
    arena: std.heap.ArenaAllocator,
    first: std.heap.BufferFirstAllocator,

    fn init(self: *MsgScratch, gpa: std.mem.Allocator) void {
        self.arena = .init(gpa);
        self.first = .init(&self.buf, self.arena.allocator());
    }

    fn deinit(self: *MsgScratch) void {
        self.arena.deinit();
    }

    fn allocator(self: *MsgScratch) std.mem.Allocator {
        return self.first.allocator();
    }
};

/// One row of a runtime-error backtrace: a function name plus the source span of
/// the active instruction in that frame (the faulting instruction for the leaf;
/// the outgoing call site for every parent). `line` is 1-based.
pub const FaultFrame = struct {
    name: []const u8,
    /// The chunk `line` is in (`Proto.chunk`).
    chunk: []const u8 = "?",
    /// The frame runs a chunk's top level (`Proto.main_chunk`).
    main_chunk: bool = false,
    /// The frame's `Proto.id`: names the chunk (and so the file) `line` is in,
    /// via `Vm.loadedChunkIndexOf`.
    proto_id: u32 = 0,
    line: u32 = 0,
    start: u32 = 0,
    end: u32 = 0,
    /// A native-body coroutine's frame (doc 73): to Lua the native itself,
    /// a C level with no location, named `module.name` (Lua's
    /// pushglobalfuncname) when `module` is set.
    native: bool = false,
    module: []const u8 = "",
    /// The `GcHeader.id` of the coroutine whose stack the frame is on, 0
    /// for the main stack (id 0 is the globals table, never a coroutine).
    thread: u32 = 0,

    /// The `.` between `module` and `name`, if any.
    pub fn dot(self: FaultFrame) []const u8 {
        return if (self.module.len != 0) "." else "";
    }
};

/// A suspended coroutine as the step debugger lists it
/// (`Vm.suspendedCoroutines`): its `GcHeader.id`, whether it has started,
/// and its call chain, deepest-first.
pub const SuspendedCoroutine = struct {
    id: u32,
    started: bool,
    frames: []FaultFrame,
};

/// Which stacks `Vm.backtraceFrames` walks: the running one, as Lua's
/// tracebacks do, or on through the resumers stopped at their resumes
/// (doc 73), as the step debugger shows the call chain.
pub const BacktraceScope = enum { running, chain };

/// Pre-unwind traceback and leaf site captured in `closeEscaped` when an
/// uncaught catchable error unwinds frames holding `<close>` variables
/// (doc 76 §6.5). Owned by `Vm.gpa` until cleared/restored by host entries,
/// `beginTopLevelEpoch`, `abandonRun`, `closeUncaught`, or `Vm.deinit`.
pub const UncaughtFault = struct {
    frames: []FaultFrame,
    chunk: []const u8 = "?",
    proto_id: u32 = 0,
    line: u32 = 0,
    start: u32 = 0,
    end: u32 = 0,
};

/// A located, human-readable description of a runtime error — what
/// `describeFault` synthesizes from the faulting frame. `start`/`end` are byte
/// offsets into the source (the faulting instruction's span); `line` is 1-based.
/// `frames` is the full call chain, **deepest-first** (leaf at index 0); the
/// top-level `message`/`line`/`start`/`end` describe that leaf frame.
pub const Fault = struct {
    message: []const u8,
    /// The chunk the location (`line`/`start`/`end`) is in (`Proto.chunk`).
    chunk: []const u8 = "?",
    /// The `Proto.id` the location (`line`/`start`/`end`) is in, which names
    /// its chunk and so its file (`Vm.loadedChunkIndexOf`).
    proto_id: u32 = 0,
    line: u32 = 0,
    start: u32 = 0,
    end: u32 = 0,
    frames: []const FaultFrame = &.{},
    /// True when `message` already carries its own `chunk:line:` location — a
    /// raised Lua value (`error`/`assert`/`badArg`), which Lua prints verbatim.
    /// The reporter must NOT append a second " at chunk:line" suffix in this case
    /// (the type-name faults, which are not self-located, still rely on it).
    self_located: bool = false,
};

/// A resolved call site: the frame, its faulting/call instruction, and its source
/// span/line. The single source of truth for "where is the call `level` frames up"
/// — shared by `describeFault`'s `.call` arm, `Vm.badArg`, and `error(msg, level)`
/// so their location logic can never drift.
pub const CallSite = struct {
    proto: *const Proto,
    base: usize,
    pc: usize,
    span: bytecode.Span,
    line: u32,
};

/// Mid-execution suspend trigger (test / debugger hook; null = never suspend, the
/// normal `run` path). At each dispatch-loop safepoint, `exec` suspends the first
/// time both conditions hold: at least `after_safepoints` safepoints have elapsed
/// **and** the running stack's call depth is `>= min_depth`. The depth gate lets a test
/// capture *inside a nested call* (`min_depth = 2`) rather than at an arbitrary
/// point; the safepoint count lets it capture mid-loop in a single frame.
pub const SuspendCtl = struct {
    min_depth: u32 = 0,
    /// With `record_safepoint_lines` on, the most entries `safepoint_lines`
    /// takes while this is armed; later safepoints still count in
    /// `safepoint_seq` but are not recorded. A replay driver whose stop is a
    /// step cap sets it to the cap: a cap that falls inside nested code is
    /// deferred until the code returns (doc 68 §8), and without the limit the
    /// index would grow as long as the nested call runs. It lives here, in
    /// `min_depth`'s padding, because a new `Vm` field reshuffles the
    /// asm-visible `Vm` offsets.
    index_limit: u32 = std.math.maxInt(u32),
    after_safepoints: u64 = 0,
    /// Optional tier-independent logical cut: suspend at the first otherwise
    /// eligible tier-0 boundary at or after this many effects have committed.
    after_committed_effects: ?u64 = null,
};

comptime {
    // `index_limit` must stay in padding (see its doc).
    std.debug.assert(@sizeOf(SuspendCtl) == 32);
}

/// `Vm.resume_at`: a frame, by its activation identity, and the pc it
/// stopped before.
pub const ResumePoint = struct { call_seq: u64, pc: usize };

/// Doc 86 §3, §5.1: what a debug session hangs on a VM (`Vm.debug`). The VM
/// calls `check` from the dispatch prologue through it, so the session
/// (`src/debug/`) depends on the VM and never the reverse.
/// An unrecordable native running live under a recording (`Vm.beginBarrier`).
pub const Barrier = struct {
    vm: *Vm,
    mode: EffectMode,

    /// The call is over: the VM records or replays again.
    pub fn end(self: Barrier) void {
        self.vm.effect_mode = self.mode;
    }
};

/// Doc 86 §9.6: the outermost host entry running (`Vm.host_entry`): a call
/// an embedding host made into a closure while the VM was idle. A keyframe
/// can be taken inside it (`Vm.canCaptureHere`) and carries it, so a
/// restored VM runs the entry to its boundary (`Vm.resumeHostEntry`) as the
/// live one did. The callee and its arguments are in the entry's frame.
pub const HostEntry = struct {
    /// `stack_top` before the entry laid out its arguments: where the host
    /// gets the stack back.
    entry_top: usize,
    /// The callee's window, above the arguments when a vararg callee got
    /// surplus ones (`bindAndPushClosure`).
    base: usize,
    /// The results the host asked for.
    want: usize,
    /// The effect log's length when the entry began: where its `call_begin`
    /// record sits.
    begin: usize,
};

/// A host resource the live VM no longer holds and a replay may still use
/// (`DebugHooks.retain`).
pub const Retained = struct {
    ctx: *anyopaque,
    release: *const fn (ctx: *anyopaque) void,
    /// What keeping it costs, for the history's budget.
    bytes: usize,
};

pub const DebugHooks = struct {
    /// The step at or after which the next prologue calls `check` whatever
    /// `flags` says: a keyframe falling due, a replay's target step. Max
    /// for none.
    next_event_step: u64 = std.math.maxInt(u64),
    /// Recording past this much log memory (`EffectLog.held`) makes the
    /// next prologue call `check` (`next_event_step` drops to 0): the
    /// session's history takes a keyframe early so the log before it can be
    /// cut. Max for none.
    log_mark: usize = std.math.maxInt(usize),
    /// The session's event bits (`debug.session.Flags`). The session sets
    /// them, and so may a transport thread while the program runs; while
    /// any is set, every prologue calls `check`.
    flags: std.atomic.Value(u32) = .init(0),
    ctx: *anyopaque,
    /// Runs in an instruction's prologue, after steps (1)–(4), with
    /// `frame.pc` published as the instruction about to run. `last` is
    /// the frame's `visit_pc` before this prologue, which already holds
    /// `pc`: a keyframe the check captures is the state after the prologue,
    /// which a restore resumes from (`resumeEntry`). It may stop the program
    /// in place, returning when the client resumes it, or end the run with
    /// `Error.DebugTerminated`. It never touches the VM heap, so neither the
    /// collection schedule nor the step count sees it.
    check: *const fn (ctx: *anyopaque, vm: *Vm, proto: *const Proto, pc: usize, last: u32) Error!void,
    /// Runs where a catchable error first leaves an instruction or a
    /// native (`catchExec`, `protectedCallSync`), before anything catches
    /// or unwinds it, so the faulting frames are live. `value` is the error
    /// value when the site already holds it, else null (`pending_error`, or
    /// a runtime fault `Vm.faultText` describes). It may stop the program
    /// in place, as `check` does; it never touches the VM heap. It cannot
    /// fail, so every catcher runs as it would undebugged: a client that
    /// ends the program here sets the terminate flag, which the next
    /// prologue acts on.
    raise: *const fn (ctx: *anyopaque, vm: *Vm, err: Error, value: ?Value) void,
    /// Bracket a protected call made in Zig (`protectedCallSync`), which no
    /// frame records: an error raised inside it is caught.
    protect_enter: *const fn (ctx: *anyopaque, vm: *Vm) Error!void,
    protect_leave: *const fn (ctx: *anyopaque, vm: *Vm) void,
    /// The error in flight has been seen by `raise`. An error passes
    /// `catchExec` once per dispatch it propagates out of, and a coroutine
    /// that dies raises its error again through its `wrap` function; each
    /// raise calls `raise` once. Cleared at the next prologue's `check`,
    /// since any error raised after guest code ran again is a new one.
    raise_seen: bool = false,
    /// How many raises `raise` has been called for. A native a site calls
    /// back into (an `xpcall` handler, a `__close`) raised on its own when
    /// this has not moved across its call: guest code that raised leaves a
    /// count behind, and the error then is not new.
    raises: u64 = 0,
    /// A native that no recording can replay (`proc.spawn`, a pipe that
    /// inherits stdio) is about to run live, while the VM records or
    /// replays (doc 86 §6.2). Returning normally lets it run, unrecorded: a
    /// history barrier. An error refuses the call, as a plain recording
    /// does. Null refuses it too.
    barrier: ?*const fn (ctx: *anyopaque, vm: *Vm) Error!void = null,
    /// A host function a replay cannot call again (doc 86 §9.6: one not
    /// `MH_FN_PURE`; `binding` null for the embedder's wait function) is
    /// about to run. True: it runs live and unrecorded, a history barrier
    /// (the session records). False: it runs as it would undebugged (the
    /// session keeps no history). An error refuses the call (a replay
    /// reaching it). Null lets every call run as undebugged.
    host_barrier: ?*const fn (ctx: *anyopaque, vm: *Vm, binding: ?*const function.HostBinding) Error!bool = null,
    /// The live VM is releasing a host resource a replay may still need
    /// (doc 86 §9.6: the host side of an `MH_FN_PURE` registration whose
    /// Native was swept). True: the session took it, and releases it once
    /// its history no longer reaches back to now. False: the caller
    /// releases it now. Runs in a sweep, so it never touches the VM heap.
    retain: ?*const fn (ctx: *anyopaque, vm: *Vm, res: Retained) bool = null,
    /// An `MH_FN_PURE` host function returned `results` (doc 86 §9.6). An
    /// error ends the call there: a replay whose call returned other than
    /// the live run's did.
    host_returned: ?*const fn (ctx: *anyopaque, vm: *Vm, binding: *const function.HostBinding, results: []const Value) Error!void = null,
    /// A replay of an embedded VM's host records found the scratch VM doing
    /// something else than the record says (doc 86 §9.6, `hostreplay.zig`),
    /// inside guest code: `what` says what. The error it returns ends the
    /// call (a replay's rewind).
    diverged: ?*const fn (ctx: *anyopaque, vm: *Vm, what: []const u8) Error = null,
    /// An embedded VM is idle at the start of a recorded host entry (doc 86
    /// §9.6, `hostops.parkClear`), before the entry logs anything: a
    /// keyframe can be taken here, which a replay resumes at the entry's
    /// first record.
    idle: ?*const fn (ctx: *anyopaque, vm: *Vm) std.mem.Allocator.Error!void = null,

    /// The `flags` bit that keeps `check` running until it clears
    /// `raise_seen`.
    pub const flag_raise_seen: u32 = 1 << 5;
    /// The `flags` bit a client's terminate sets: the next prologue ends the
    /// run. An embedding host's entry also reads it on the way out (doc 86
    /// §9.4), since a terminate chosen at an error stop may meet no
    /// prologue before the entry returns.
    pub const flag_terminate: u32 = 1 << 1;

    pub fn terminateRequested(self: *const DebugHooks) bool {
        return self.flags.load(.acquire) & flag_terminate != 0;
    }

    /// The terminate is spent: the run it ended has unwound to its host.
    pub fn clearTerminate(self: *DebugHooks) void {
        _ = self.flags.fetchAnd(~flag_terminate, .acq_rel);
    }

    /// A catchable error `err` is leaving an instruction or a native.
    pub fn onRaise(self: *DebugHooks, vm: *Vm, err: Error, raised: ?Value) void {
        if (self.raise_seen or !catchable(err)) return;
        self.markRaiseSeen();
        self.raises +%= 1;
        self.raise(self.ctx, vm, err, raised);
    }

    /// A native that a site called (`handler`) raised `err` out of itself,
    /// with no guest code between the error that brought the site here and
    /// this one: a raise of its own, though `raise_seen` still holds. `seen`
    /// is `raises` as it was before the call; if it moved, guest code raised
    /// inside the call and the dispatch already reported it.
    pub fn onNativeRaise(self: *DebugHooks, vm: *Vm, handler: Value, seen: u64, err: Error, raised: ?Value) void {
        if (self.raises != seen or !(handler.isHeap() and handler.heapType() == .native)) return;
        self.raise_seen = false;
        self.onRaise(vm, err, raised);
    }

    /// The error about to be raised again was already seen (`raise_seen`).
    pub fn markRaiseSeen(self: *DebugHooks) void {
        self.raise_seen = true;
        _ = self.flags.fetchOr(flag_raise_seen, .acq_rel);
    }
};

/// The tier-0 virtual machine. Owns the resources a running program needs that
/// outlive a single frame: the object heap, the global table, and the shared
/// register/call stack.
/// The interned metamethod-name strings the VM dispatches on, built once in
/// `Vm.init` so a metamethod lookup never re-interns a `"__index"` key on the
/// hot path. Each is a heap-string `Value` (or `nil` before `init` runs / in a
/// bare VM). GC-rooted via `forEachRootHeader` so a collection mid-dispatch
/// cannot sweep them. Chunk 2a needs only these three; chunk 2b grows the set
/// (`__add`, `__eq`, `__concat`, …) the same way.
/// The interned metamethod-name strings, cached once so dispatch never
/// re-interns. Each field `foo` holds the interned string `"__foo"` — the
/// `"__" ++ field` mapping is exploited by `internMetamethodNames` and
/// `forEachRootHeader` (both `inline for` over these fields), so adding a
/// metamethod is a one-line field addition here. All `nil` in a bare VM.
const MetamethodNames = struct {
    // -- chunk 2a: indexing + metatable protection --
    /// `"__index"` — read fallback for an absent key (table or function).
    index: Value = Value.nil(),
    /// `"__newindex"` — write fallback for an absent key (table or function).
    newindex: Value = Value.nil(),
    /// `"__metatable"` — when present, `getmetatable` returns it and
    /// `setmetatable` refuses to change the (protected) metatable.
    metatable: Value = Value.nil(),
    // -- chunk 2b: arithmetic (fired when an operand is not a number) --
    add: Value = Value.nil(),
    sub: Value = Value.nil(),
    mul: Value = Value.nil(),
    div: Value = Value.nil(),
    mod: Value = Value.nil(),
    pow: Value = Value.nil(),
    idiv: Value = Value.nil(),
    /// `"__unm"` — unary minus; handler called as `h(v, v)` (operand twice).
    unm: Value = Value.nil(),
    // -- chunk 2b: bitwise (fired when an operand has no integer form) --
    band: Value = Value.nil(),
    bor: Value = Value.nil(),
    bxor: Value = Value.nil(),
    /// `"__bnot"` — unary bitwise-not; handler called as `h(v, v)`.
    bnot: Value = Value.nil(),
    shl: Value = Value.nil(),
    shr: Value = Value.nil(),
    /// `"__sar"` — `a ~>> b` (arithmetic right shift; mahina extension).
    sar: Value = Value.nil(),
    // -- chunk 2b: other operators --
    /// `"__concat"` — `a .. b` when an operand is not a string/number.
    concat: Value = Value.nil(),
    /// `"__len"` — `#t` for a table (overrides the raw border length).
    len: Value = Value.nil(),
    /// `"__eq"` — `a == b` only when both are tables and raw-unequal.
    eq: Value = Value.nil(),
    /// `"__lt"` — `a < b` (and `a > b` ≡ `b < a`) when not raw-comparable.
    lt: Value = Value.nil(),
    /// `"__le"` — `a <= b` (and `a >= b` ≡ `b <= a`) when not raw-comparable.
    le: Value = Value.nil(),
    /// `"__call"` — calling a non-callable value: `h(value, args...)`.
    call: Value = Value.nil(),
    /// `"__tostring"` — `tostring(v)` / `print(v)`; must return a string.
    tostring: Value = Value.nil(),
    /// `"__close"` — a to-be-closed variable's value going out of scope:
    /// `h(value, err)` (doc 76 §6).
    close: Value = Value.nil(),
};

/// Doc 86 §9.6: what an embedding host's calls into the VM may do. A
/// packed byte in `Vm.host_flags`: a flag added here never reorders the
/// Vm (its hot fields' offsets are pinned in `asm/offsets_x64.inc`).
pub const HostFlags = packed struct(u8) {
    /// The host logs what its `MH_FN_EFFECT` functions and its wait do (a
    /// recording C API box, `capi.setRecording`), so under a debug session
    /// neither is a history barrier: a replay performs the host's records
    /// instead of calling them. A scratch VM has it as its live VM has.
    logged: bool = false,
    /// Set while an `MH_FN_PURE` host function runs. Any call into guest
    /// code (`callValue`) then fails with `GuestCallRefused`.
    guest_calls_refused: bool = false,
    _pad: u6 = 0,
};

pub const Vm = struct {
    gpa: std.mem.Allocator,
    /// The object heap (strings, tables, closures, …). Owns every heap value a
    /// running program produces; freed wholesale by `deinit`. **Heap-allocated
    /// with a stable address** (doc 24 D3/D5): `Vm` is a by-value struct that
    /// may move, but tier-1b native pages bake `&heap.gc_stress` /
    /// `&heap.object_count` / `&heap.next_gc` (the `guard_gc` budget guard) and
    /// the `*Heap` itself (the `tostr_*` callout arg) as imm64s — the same
    /// stability contract as `NativeSeedCtx`. Created by `initBare`; owned
    /// here (`deinit` destroys it).
    heap: *gc.Heap,
    /// The global environment: a table keyed by interned name strings. Free
    /// (non-local) names read and write here; the base library installs here.
    globals: *table.Table,
    /// The main program's stack (doc 73 §5.1).
    main_stack: coroutine.Stack,
    /// The running coroutine, or null when the main program runs.
    current: ?*coroutine.Thread = null,
    /// The main stack's state while a coroutine runs (`current != null`).
    main_saved: coroutine.SavedContext = undefined,
    /// The main program as a `thread` value, made by the first
    /// `coroutine.running()` there: it has no stack of its own.
    main_thread: ?*coroutine.Thread = null,
    /// Shared register/call stack, **struct-of-arrays** (docs/design/09): the
    /// `Value.Tag` discriminant lane and the raw 8-byte `Value.payload.bits` lane,
    /// stored in parallel so the hot tier-0 arms address a 1-byte tag (scale-1)
    /// and an 8-byte payload (scale-8) with no 16-byte index scaling and no
    /// 16-byte arithmetic-temporary spill. Both fixed-size and never reallocated
    /// (see `stack_slots`), so frame windows stay valid across nested calls.
    /// `tags.len == payloads.len == total_stack_slots` always. Doc 73 §5.1: these
    /// and the other `coroutine.SavedContext` fields describe whichever stack
    /// is running (`main_stack` or a coroutine's).
    tags: []u8,
    payloads: []u64,
    /// A reusable `[]Value` scratch buffer, absolute-indexed exactly like the
    /// register file, used **only** at the native / `callValue` boundary to
    /// materialize the contiguous `[]Value` arg/result slices the native ABI
    /// still speaks (gather operands in, scatter results back). Off the hot
    /// arithmetic path. Nesting-safe: `callValue` parks nested args at higher
    /// absolute indices, so a nested native's scratch region is disjoint from its
    /// caller's — the same disjointness the SoA register file itself relies on.
    boundary_scratch: []Value,
    /// Doc 61 §6.1: the collector's register keep-set, one bit per stack slot
    /// (`stack_slots` bits, 8 KiB), rebuilt by every root walk
    /// (`fillKeep`) over `[0, stack_top)`. A set bit is rooted; a clear
    /// bit is a dead window slot that `collect` scrubs to nil before the
    /// sweep. Allocated once at init, so a collection allocates nothing.
    gc_keep: []u64,
    /// Every host fn writes its results here (`callHostNative`), never into
    /// its caller's `out`. The caller's `out` can alias the host's `args`
    /// (`pcall`, `__call`), and it can reach past `stack_top`, where a nested
    /// `mh_call` from the host would overwrite results the host already
    /// wrote. A stack: each active host call holds `[lo, lo + want)` and
    /// nested ones go above it. Allocated on the first host call, so a VM
    /// with no host fns doesn't pay for it. Not a GC root, as `out` never was:
    /// the host keeps what it returns alive until it returns.
    host_out: []Value = &.{},
    host_out_top: usize = 0,
    /// Current call depth (number of active frames; guarded by `depth_limit`).
    depth: u32 = 0,
    /// Per-stack frame depth cap (`max_call_depth`, raised to
    /// `max_error_call_depth` inside `enterErrorLimits`).
    depth_limit: u32 = max_call_depth,
    /// Per-stack register slot cap (`stack_slots`, raised to `error_reg_limit`
    /// inside `enterErrorLimits`).
    reg_limit: usize = stack_slots,
    /// High-water mark of live register slots across all active frames:
    /// `stack[0 .. stack_top]` is exactly the live window the collector scans.
    /// Raised atomically with each `pushFrame` and recomputed on every pop, so it
    /// always reflects the deepest active frame (frame windows stack contiguously
    /// upward).
    stack_top: usize = 0,
    /// Dynamic multi-return "top": the absolute end of the live results a multret
    /// producer (`call`/`ret`/native with `c == all_results`) just wrote. Valid
    /// **only** for the single instruction that immediately follows the producer —
    /// its designated consumer (an outer call's argument list, or a `ret`). The
    /// compiler emits producer and consumer adjacently, and `reg_top_pending`
    /// makes that one-instruction gap atomic w.r.t. the GC/suspend safepoint, so
    /// `reg_top` never has to be GC-rooted or serialized: no collection or
    /// snapshot can land between the two.
    reg_top: usize = 0,
    /// Set by a multret producer, cleared by its consumer. Gates the safepoint
    /// (`exec` loop) so a producer→consumer pair is indivisible — see `reg_top`.
    reg_top_pending: bool = false,
    /// The **explicit** call stack: `frames[0..depth]` are the active frames,
    /// bottom (main) at index 0. Replaces host-stack recursion — `exec` loops over
    /// this array, so each frame's cursor (`pc`/`base`/return-wiring) is first-class
    /// state that the collector roots (via `forEachRootHeader`, keeping every
    /// frame's prototype constants alive) and the keyframe serializer captures for
    /// mid-execution resume. Sized to the call-depth bound, so it never allocates.
    /// Behind a pointer (doc 73 P0): each coroutine owns its own array and a
    /// switch repoints this, so the array's address is stable but not fixed
    /// relative to `Vm` (native code and `hostcall_x64.S` load it).
    frames: *[max_error_call_depth]CallFrame,
    /// Next transient activation identity. Monotonic for this VM run; exhaustion
    /// is checked at frame push so a wrapped/duplicate identity is never exposed.
    next_call_seq: u64 = 0,
    /// Current native→VM reentry nesting (`callValue`). Bounded by
    /// `max_native_reentry` to keep a `pcall`/comparator chain from overflowing the
    /// Zig host stack. Incremented around each nested `execWith`, restored after.
    native_reentry_depth: u16 = 0,
    /// Doc 86 §9.6: the outermost host entry, while one recorded for
    /// history runs (`runHostEntry`, `resumeHostEntry`). Its own reentry is
    /// the one a keyframe may be taken inside (`canCaptureHere`).
    host_entry: ?HostEntry = null,
    /// Doc 86 §9.6: what the embedding host's calls may do (`HostFlags`).
    /// One byte, so the flags never move the Vm's hot fields.
    host_flags: HostFlags = .{},
    /// The native `callValue` is running (`callNativeUnparked`), and the
    /// depth it runs at. A native called by a native has no Lua call site:
    /// while no frame has been pushed above it, error levels and
    /// bad-argument messages see a C caller there, as in Lua (`pcall(error,
    /// "x")` raises a bare `x`). Saved and restored around each call; two
    /// scalars rather than an optional struct, so that is four moves.
    unparked_native: ?*const function.Native = null,
    unparked_depth: u32 = 0,
    /// The in-flight Lua error value, set by `error`/`assert` (and read by
    /// `pcall`/`xpcall`). Non-null only between a raise and the nearest protected
    /// boundary that catches it — every `pcall` clears it. A **GC root while set**
    /// (`forEachRootHeader`) and **transient**: like `reg_top`, it is never
    /// serialized and must be null at any suspend safepoint (a snapshot taken
    /// mid-unwind could not resume). Runtime faults (`TypeError`, …) leave this
    /// null and are turned into a value lazily at the catch via `synthErrorValue`.
    pending_error: ?Value = null,
    /// What the second step of a fused `get_index2`/`set_index2` faulted
    /// on (`fusedSecondFault`). Its first step produced that value and no
    /// register holds it, so `describeFault` cannot probe it later. Keyed
    /// by the faulting frame's activation (`call_seq`): a fault at an op
    /// ends its activation, so no later fault matches. It holds only
    /// static text, no heap reference, so it is no GC root and is never
    /// cleared or serialized.
    fused_fault: ?FusedFault = null,
    /// Pre-unwind traceback + leaf site for an escaping error with `<close>`
    /// handlers (`closeEscaped`). Freed on clear / restore / deinit.
    uncaught_fault: ?UncaughtFault = null,
    /// Doc 68 §5.1: the state a resumable native left when it signalled
    /// `error.ActivateNative`, for its activation's first step (or the Zig
    /// fallback, `nativeUnparkedFailed`) to take. Set and taken within one
    /// call, never across a stop (an activation's first pc is a system
    /// proto's, which no suspend stops at), so it is never serialized. Its
    /// `value` is a GC root (`forEachRootHeader`): the activation's entry
    /// dispatches an instruction, a safepoint, before its first step.
    act_seed: ?native_act.Seed = null,
    /// Open upvalues, keyed by absolute stack index and kept in ascending
    /// slot order, one cell per slot. Searched from the end on capture (to
    /// share a cell), and popped from the end on scope/frame exit (to close
    /// cells over dying slots). Doc 54 P1: mutated ONLY through the
    /// centralized methods that own the order and `open_upvalue_ceiling`
    /// (`appendOpenUpvalue`, `closeUpvaluesFrom`, `clearOpenUpvalues`) —
    /// direct list writes would break the order, or let the ceiling go
    /// stale-LOW, the one unsound direction.
    open_upvalues: std.ArrayList(OpenUpvalue) = .empty,
    /// Doc 54 P1: `index + 1` of the last (highest) cell in `open_upvalues`,
    /// 0 when none is open. It is the one-load check of the inline native pop
    /// and of `closeUpvaluesFrom` (`ceiling <= from` ⇒ no open cell at or
    /// above `from`). Kept exact by every mutation; the keyframe restorer
    /// republishes it through `appendOpenUpvalue`. A stale-HIGH value would
    /// only decline a pop spuriously (fail closed); stale-LOW is unsound.
    open_upvalue_ceiling: usize = 0,
    /// Where the `print` host-effect writes. `null` means the process's buffered
    /// stdout (`io.zig`); a test (or a future effect recorder) can point this at
    /// an in-memory writer to capture output without touching the real stdout.
    out: ?*io.Writer = null,
    /// Where `warn` writes (parallel to `out`). `null` means the process's buffered
    /// stderr (`io.zig`); a test points this at an in-memory writer to capture the
    /// warning text. Diagnostics go to stderr so they never interleave with a
    /// program's stdout.
    err: ?*io.Writer = null,
    /// Lua 5.4 `warn` system enabled, toggled by the `@on`/`@off` control messages.
    /// Whether a warning prints is observable, so a keyframe carries it (doc 86
    /// §6.1).
    warn_enabled: bool = true,
    /// Trace recorder state: hotness counters, the trace cache, and the
    /// in-progress recording. Disabled by default (`trace.config.enabled`), so
    /// the VM behaves exactly as before Phase 5 until `--trace` flips it on.
    /// Recording is transparent — tier-0 still executes everything.
    trace: trace.TraceState,
    /// Monotonic count of dispatch-loop safepoints reached (one per instruction
    /// boundary, before dispatch). Drives the `suspend_ctl` trigger. Free-running;
    /// GC frequency is independent of it (a collection is invisible).
    safepoint_seq: u64 = 0,
    /// Mid-execution suspend trigger, or null (never suspend — the normal path).
    /// Armed by a test / future debugger to capture a resumable keyframe.
    /// Write through `setSuspendCtl` only (it owns a `trace.fast_block` bit).
    suspend_ctl: ?SuspendCtl = null,
    /// Doc 86 §3: the debug session attached to this VM, or null in every
    /// run that is not being debugged. Set by `debug.Session.attach`, which
    /// also holds the JIT suspended, so a session dispatches `.full` and
    /// its check runs in every prologue.
    debug: ?*DebugHooks = null,
    /// Doc 86 §6.1: the instruction a stop left the dispatch at, with
    /// prologue steps (1)–(4) already run for it — the collection check,
    /// the `safepoint_seq` count, the line index and the suspend check
    /// itself. Set by the step-(4) suspend and by a mid-execution restore;
    /// the next dispatch of that frame at that pc enters at step (5)
    /// (`resumeEntry`), so a stop and its resume count the step once, as
    /// the uninterrupted run does. Any other entry leaves it alone.
    resume_at: ?ResumePoint = null,
    /// Doc 21 Phase A (the H-5(i) fix): absolute description of the only live
    /// stack content after a genuine top-level finish — the returned result
    /// span. Published by public `exec` alone (the single top-level authority;
    /// a reentrant depth-0 `callValue` boundary pop must never stamp it),
    /// VALIDATED — not trusted — by snapshot capture (`depth == 0`, matching
    /// `stack_top`, in-bounds span), and invalidated by anything that reuses
    /// the stack (`pushFrameVararg`, `beginTopLevelEpoch`, `callValue` entry,
    /// the `protectedCall` manual unwind). Through `fillKeep`, the collector
    /// roots only the span and capture tombstones every slot outside it, so
    /// the final snapshot is a pure function of the program's logical result
    /// regardless of which tier produced the state.
    final_cut: ?FinalCut = null,
    /// Effect-log mode (F2d): `off` (default — natives run normally, nothing
    /// logged), `record` (run effects + append each result to `effect_log`), or
    /// `replay` (do NOT call effects — feed back the logged result in call order).
    effect_mode: EffectMode = .off,
    /// The ordered nondeterministic-input log. In `record` it grows; in `replay`
    /// it is consumed front-to-back via `effect_cursor`. The VM's own unless
    /// `shareEffectLog` handed it another's: a debug session's VMs all use the
    /// session's (doc 86 §6.1). It holds no heap value, so it outlives any VM.
    effect_log: *EffectLog,
    /// Whether `effect_log` is this VM's own, freed with it.
    effect_log_owned: bool = true,
    /// Replay read position into `effect_log` (next effect to feed back).
    effect_cursor: usize = 0,
    /// Doc 65 §4.5: the cap on the encoded effect log in `record`, in bytes
    /// (0: none). A recording that would grow past it fails with the
    /// non-catchable `EffectLogLimit`; entries are never dropped.
    effect_log_limit: usize = default_effect_log_limit,
    /// Doc 65 §4.4: whether a failed `io`/`os` call raises or returns Lua's
    /// `nil, msg, code`. Pinned into the log at the first host operation
    /// that can fail (`noteIoErrorMode`), so a replay under the other mode
    /// refuses.
    io_errors: system.IoErrors = .raise,
    /// Whether this session has pinned `io_errors` (like
    /// `unicode_version_pinned`; a keyframe carries it).
    io_errors_pinned: bool = false,
    /// Doc 65 §7: the status `os.exit` ended the program with, read by the
    /// host when a run returns `Error.Exit`. C's `exit` takes an `int`.
    exit_status: i32 = 0,
    /// Mode-independent logical count of successfully committed host effects.
    /// Unlike `effect_cursor` (replay-only), this advances once in off, record,
    /// and replay through `onEffectCommitted`. A keyframe carries it (doc 86
    /// §6.1), so a resumed run's effect cuts land where the original's did.
    committed_effect_seq: u64 = 0,
    /// S-C: whether this session has already pinned its Unicode version (logged in
    /// `record` / consumed in `replay`) at the first `upper`/`lower`. A keyframe
    /// carries it (doc 86 §6.1): log compaction drops the prefix the pin was
    /// logged in, so it cannot be re-derived from the log.
    unicode_version_pinned: bool = false,
    /// Embedder-supplied clock for `os.clock`/`os.nsclock` and the reading it
    /// counts from (null = none injected). Set through `setClockSource`, never
    /// directly. The interpreter holds no platform clock; the host that builds
    /// the VM sets this (`main.zig` native, the JS host on wasm, a fake in
    /// tests). A clock read in `off`/`record` mode with none set fails with
    /// `ClockUnavailable`; `replay` never reads it.
    clock: ?Clock = null,
    /// The last clock value the program got, in nanoseconds since its zero
    /// (0 before the first read). Set from each committed `.clock` result
    /// in every mode, so a recording and its replay agree. A keyframe
    /// carries it (doc 86 §6.1), and `setClockSource` puts the zero so a
    /// restored VM that records goes on counting from it.
    clock_last_ns: i64 = 0,
    /// Embedder-supplied entropy for `random()`'s seed (null = none injected).
    /// Read once, lazily, on the first `random()` in `off`/`record`; `replay`
    /// reads the seed from the log instead. No source set ⇒ the fixed
    /// `default_random_seed` (still logged, so replay needs no source either).
    random_seed_source: ?RandomSeedSource = null,
    /// The host system (doc 65 §5; null = none). Read in `off`/`record`;
    /// `replay` feeds every result from the log and never calls it. With none,
    /// `require`/`loadfile`/`dofile` find no files and a group's natives that
    /// were installed anyway (a replay VM) report the `other` error class.
    system: ?HostSystem = null,
    /// The interface groups whose natives are installed (`enableSystem`).
    system_groups: system.Groups = .none,
    /// The VM's PRNG, seeded lazily from the first `random()` call's seed (an
    /// effect). `std.Random.Xoshiro256` is pinned *by name* (not `DefaultPrng`) so
    /// the draw stream is a stable part of the language: a given seed reproduces
    /// the same sequence across runs and across the native/wasm engines.
    rng: ?std.Random.Xoshiro256 = null,
    /// When true, append the source line of each safepoint's pending
    /// instruction to `safepoint_lines` (the replay driver's line-grain index).
    /// Off by default so tier-0 pays nothing — the normal run path is untouched.
    /// Write through `setRecordSafepointLines` only (it owns a `trace.fast_block` bit).
    record_safepoint_lines: bool = false,
    /// Line-per-safepoint index built when `record_safepoint_lines` is on:
    /// `safepoint_lines[k-1]` is where the instruction pending at safepoint k
    /// is (1-based, matching `safepoint_seq`). Owned by the VM; lets the
    /// replay UI offer line-grain stepping with no extra wasm round-trips.
    safepoint_lines: std.ArrayList(SafepointLine) = .empty,
    /// Interned metamethod-name strings (`__index`/`__newindex`/`__metatable`),
    /// built once in `init`. Left all-`nil` in a bare VM (`initBare`); the
    /// keyframe restorer rebuilds them after seeding the heap. GC-rooted via
    /// `forEachRootHeader`.
    mm: MetamethodNames = .{},
    /// The interned `type(v)` result strings, indexed by `Value.TypeName`, so
    /// `type` never re-interns (it hashed its result on every call). Interned
    /// and rooted with `mm`; all `nil` in a bare VM.
    type_names: [@typeInfo(Value.TypeName).@"enum".field_names.len]Value = @splat(Value.nil()),
    /// `math.type(v)`'s two result strings, "integer" then "float", cached
    /// beside `type_names` for the same reason. Interned and rooted with `mm`;
    /// both `nil` in a bare VM.
    subtype_names: [2]Value = @splat(Value.nil()),
    /// The shared built-in **string metatable** (chunk 2a / M3): a table whose
    /// `__index` is the `string` module table, so indexing a string with an
    /// absent raw key flows through to the string library and `("x"):upper()`
    /// works. Built once after `installBaseLib`; `null` in a bare VM until the
    /// restorer rebinds it. Referenced from the VM (not `globals`), so it is
    /// GC-rooted explicitly via `forEachRootHeader`.
    string_metatable: ?*table.Table = null,
    /// The shared metatable of every file handle (doc 65 §4.1): `__index` is
    /// the hidden `@file` methods table, `__name` is `"FILE*"`. Built by
    /// `initIoStreams`; a VM-level root like `string_metatable`.
    file_metatable: ?*table.Table = null,
    /// The handle methods (`file:read`, …), the file metatable's `__index`:
    /// the `stdio.methods_module` rows install here, not into a global
    /// (`getOrCreateModuleTable`). Rooted through `file_metatable` too;
    /// restore rebinds it from there.
    file_methods: ?*table.Table = null,
    /// The natives the library hands back to the program (`function.
    /// LibNative`), filled by `defineNative` and the keyframe restorer.
    /// VM-level roots, so they survive the program dropping every other
    /// reference (`next = nil`).
    lib_natives: [@typeInfo(function.LibNative).@"enum".field_names.len]?*function.Native = @splat(null),
    /// `io.input()` / `io.output()`: the handles `io.read`/`io.lines` and
    /// `io.write` act on. Output starts as stdout; input as stdin when the
    /// `stdio` group is on, else none. VM-level roots.
    io_input: ?*File = null,
    io_output: ?*File = null,
    /// The next file handle id (doc 65 §4.1): a deterministic counter, so a
    /// replay assigns the ids the recording did. 0–2 are the standard streams.
    next_file_id: system.FileId = 3,
    /// Scratch for assembling a read that spans host buffers (`stdlib/io.zig`),
    /// reused across reads so a line loop does not allocate per line.
    io_scratch: std.ArrayList(u8) = .empty,
    /// Chunks compiled at runtime by `load`/`loadfile`/`dofile`. A `load` closure
    /// can outlive the call that created it, so the VM owns each compiled `Chunk`
    /// (its arena holds the proto tree) plus a NUL-terminated copy of the source
    /// it was compiled from (the keyframe recompiles it on restore, L-2). Freed
    /// in `deinit` in append order.
    loaded_chunks: std.ArrayList(LoadedChunk) = .empty,
    /// The root program a keyframe restore recompiled into this VM
    /// (`keyframeser.restore`), owned like `loaded_chunks`; null in a VM the
    /// host runs its own chunk in.
    root_chunk: ?LoadedChunk = null,
    /// Doc 73: the frame a coroutine whose body is a native runs it from
    /// (`coroutine.native_body_source`), compiled the first time one starts
    /// (`nativeBodyProto`). No constants, so compiling it touches no heap.
    native_body_chunk: ?compiler.Chunk = null,
    /// Doc 73 §7: the task library's functions (`TaskFn`), from
    /// `stdlib/task.lua`, which the first `intrinsic` compiles (`taskLib`)
    /// into `loaded_chunks`.
    /// Null in a VM that never ran async code. A VM-level root.
    task_lib: ?*table.Table = null,
    /// Doc 92 §5.5: the VM's package map (owned clone) and optional host reader.
    pkg_map_owned: ?pkg_map.OwnedPackageMap = null,
    pkg_map: pkg_map.PackageMap = .{},
    package_reader: ?pkg_map.PackageReader = null,
    /// Doc 92 §5.3: off-heap remembered `(owner, name) -> pkg:...` resolutions.
    pkg_resolved: pkg_map.ResolvedCache = .{},
    /// Doc 73 §7.5: the host's way to wait for its operations, if it has
    /// one (the C API's `mh_set_wait_fn`). The host owns it.
    host_wait: ?*const HostWait = null,
    /// Doc 73 §7.6: the host that runs `aio` operations (`enableAio`); the
    /// host owns it. Null in a replay, which takes the completions from
    /// the log.
    aio: ?system.AsyncHost = null,
    /// True once `enableAio` has been called on this VM (even with a null
    /// replay host), so `require("aio")` can tell an enabled-then-cleared
    /// built-in from an uninstalled one without inspecting mutable globals.
    aio_enabled: bool = false,
    /// The `aio` operations in flight, by id: each one's record
    /// (`stdlib/aio.zig`). Made on the first operation. A VM-level root.
    aio_ops: ?*table.Table = null,
    /// The next `aio` operation id: a deterministic counter, so a replay
    /// numbers the operations as the recording did.
    aio_next_id: u64 = 1,
    /// How many entries `aio_ops` holds. While any do, the task library's
    /// host wait takes an `aio` completion (`stdaio.wait`).
    aio_inflight: u32 = 0,
    /// The operations a keyframe restore left in flight: ids below
    /// `aio_live_from`. No host is running them, so a live wait refuses
    /// while any remain; a replay settles them from the log.
    aio_restored: u32 = 0,
    aio_live_from: u64 = 0,
    /// Next proto id to hand out. Seeded to the static chunk's proto count in
    /// `run`/`start` so every dynamically-`load`ed proto gets a globally-unique id
    /// across the static + dynamic trees — purely so snapshot serialization can
    /// resolve a `proto_id` to exactly one proto (the pointer-based JIT ignores
    /// ids). 0 until seeded.
    next_proto_id: u32 = 0,

    /// Host-registered proto trees kept GC-alive across the **compile→run window**
    /// (docs/design/03 §"Chunk-constant rooting"). A compiled `Chunk`'s interned
    /// string constants are otherwise rooted only transitively via a live closure
    /// (`gc.markProtoConstants`, reached from a frame closure) — so a host that
    /// compiles chunk B, then runs chunk A (which GCs), then runs B would have B's
    /// literals swept before B ever runs, dangling its `load_const`s. `retainChunk`
    /// adds B's root proto here; `forEachRootHeader` roots its whole tree's heap
    /// constants, so a keyframe (which carries every unswept object, doc 61
    /// Phase K) keeps their ids across a snapshot straddle — retained chunks
    /// are host-authored program image, re-supplied on restore like the main
    /// `root`.
    ///
    /// **Borrows only** (non-owning): the host still owns each `Chunk` and frees it.
    /// Contract: `releaseChunk(proto)` BEFORE the host `Chunk.deinit()`s the tree,
    /// and one `retainChunk` per `releaseChunk`. The snapshot guarantee is scoped to
    /// UNRUN chunks (once run, a closure roots the constants → `releaseChunk`).
    retained_chunks: std.ArrayList(*const Proto) = .empty,

    /// Embedding (doc 59 §3.2): the host-ref registry backing the C API's
    /// `mh_ref` — values the host holds across the boundary, GC-rooted for as
    /// long as the ref lives. Slots are generational (a freed-and-reused index
    /// bumps `generation`, so a stale ref is a deterministic API error, never a
    /// dangling read); freed slots hold nil so the root walk cannot mark stale
    /// pointers. Rooted by the collector (`forEachRootHeader`). A keyframe
    /// carries the table, its generations and the free list (doc 86 §6.1,
    /// `HostRoots`), since they root objects.
    host_refs: std.ArrayList(HostRefSlot) = .empty,
    /// Free slot indices for `host_refs` (LIFO reuse).
    host_ref_free_list: std.ArrayList(u32) = .empty,
    /// Embedding (doc 59 §3.3): the parked-results root. `callValue` unroots its
    /// results the moment it returns (it restores `stack_top`), so the C API
    /// copies every heap value it hands across the boundary in here; the park is
    /// cleared at the next idle-VM C entry that can allocate or run guest code.
    /// `.gc` walk only, like `host_refs`.
    ///
    /// Split for locality: the first `parked_inline.len` values live inline in
    /// the Vm struct (lines the entry path keeps warm), the ArrayList is
    /// overflow only. The typical entry parks 1–3 values (callee + args, or a
    /// result); storing those into a separately heap-allocated backing buffer
    /// made the park store the single hottest instruction of `mh_call` (a cold
    /// line touched once per call, ~1/3 of the whole crossing). The logical
    /// park is the concatenation inline[0..parked_inline_len] ++ items.
    parked_results: std.ArrayList(Value) = .empty,
    parked_inline: [6]Value = @splat(Value.nil()),
    parked_inline_len: u32 = 0,
    /// Test builds only (doc 60 §6.1): when set, `runFastPath` decides from
    /// the ten fields directly (`fastBlockReference`) instead of the packed
    /// `trace.fast_block`, so a differential test's reference leg cannot share
    /// a mask bug with the leg under test. Read only under `builtin.is_test`,
    /// but a plain `bool` in every build: the hand-written host-call entry's
    /// offsets file (doc 60 §3.2) must hold for test and library builds
    /// alike, so no `Vm` field's type may depend on the build.
    reference_dispatch: bool = false,
    /// Doc 92 §5.5 (M3/M4/L3/L4): a VM's package map may be set at most once
    /// before guest code runs or recording starts, and never replaced or
    /// cleared. Exception: a VM restored from a keyframe (`pkg_map_restored`)
    /// may attach a reader once with an equal map.
    pkg_map_set: bool = false,
    pkg_map_restored: bool = false,
    pkg_map_locked: bool = false,

    /// One `safepoint_lines` entry: the 1-based source line of a safepoint's
    /// pending instruction (0 = no span) and the `Proto.id` it is in, which
    /// names its chunk and so its file (`loadedChunkIndexOf`).
    pub const SafepointLine = struct {
        proto_id: u32,
        line: u32,
        /// Whether a suspend due at this safepoint stops here
        /// (`canSuspendHere`). False inside a native's Zig re-entry, where a
        /// suspend is deferred to the first boundary after it returns
        /// (doc 68 §8), and while a multret result is pending. The replay UI
        /// offers only stoppable steps.
        stoppable: bool,
    };

    /// A runtime-compiled chunk owned by the VM: the `Chunk` (whose arena owns the
    /// proto tree) and the NUL-terminated source the protos borrow.
    pub const LoadedChunk = struct {
        chunk: compiler.Chunk,
        source: [:0]u8,
    };

    /// One `host_refs` slot: the rooted value and the slot's generation counter.
    pub const HostRefSlot = struct {
        value: Value = Value.nil(),
        generation: u32 = 0,
    };

    /// Keep a host-compiled proto tree's constants GC-rooted across the compile→run
    /// window (see `retained_chunks`). Borrow only — the caller keeps ownership and
    /// MUST `releaseChunk` before freeing the `Chunk`.
    pub fn retainChunk(self: *Vm, proto: *const Proto) Error!void {
        try self.retained_chunks.append(self.gpa, proto);
    }

    /// Drop a `retainChunk` root. `orderedRemove` (NOT `swapRemove`) so surviving
    /// borrows keep their relative order — retained constants serialize in
    /// root-discovery order, so reordering survivors would change snapshot bytes
    /// (docs/design/03). A pointer not currently retained is a no-op.
    pub fn releaseChunk(self: *Vm, proto: *const Proto) void {
        for (self.retained_chunks.items, 0..) |p, i| {
            if (p == proto) {
                _ = self.retained_chunks.orderedRemove(i);
                return;
            }
        }
    }

    /// Root every heap constant in a proto tree through `cb` (mirrors
    /// `gc.markProtoConstants`, but emits headers so it serves both the collector and
    /// the loaded-chunk pin). Compiler-produced protos only (the `retainChunk` contract):
    /// the compiler emits exactly interned-string and scalar constants, never a
    /// `row_view` fat value — so `isHeap → asHeap` is complete, matching the item-5
    /// trace-const loop.
    fn rootProtoConsts(
        proto: *const Proto,
        ctx: anytype,
        comptime cb: fn (@TypeOf(ctx), *object.GcHeader) void,
    ) void {
        for (proto.constants) |v| if (v.isHeap()) cb(ctx, v.asHeap());
        for (proto.protos) |child| rootProtoConsts(child, ctx, cb);
    }

    fn pinHeader(_: void, h: *object.GcHeader) void {
        h.flags.pinned = true;
    }

    /// Take VM-lifetime ownership of a dynamically compiled chunk (`load`, the
    /// C API's compile/eval, keyframe restore — the single funnel for all
    /// `loaded_chunks` appends). Appends, then **pins** every heap constant in
    /// the proto tree: `loaded_chunks` never shrinks, so its constants are
    /// immortal, and pinning lets the `.gc` root walk skip them entirely.
    /// Re-rooting every loaded chunk's constant tree each GC cycle made every
    /// cycle O(all chunks ever loaded) — quadratic for a guest (or embedder)
    /// that compiles in a loop. Pinned objects survive sweep unmarked
    /// (`gc.Heap.sweep`) and are freed at heap teardown like everything else;
    /// liveness is unchanged (these constants were unconditionally rooted
    /// before), so determinism and heap ids are untouched. Keyframes carry
    /// them like every other unswept object (doc 61 Phase K) and know nothing
    /// of pinning. On append failure the caller still owns
    /// chunk + source (the append-first OOM contracts at the call sites hold).
    /// The index into `loaded_chunks` of the chunk that compiled proto `id`, or
    /// null for the host's static chunk (ids below the first loaded chunk's).
    /// Each chunk owns the id range `[root.id, root.id + proto_count)`. Cold:
    /// error reporting and tooling only.
    pub fn loadedChunkIndexOf(self: *const Vm, id: u32) ?usize {
        for (self.loaded_chunks.items, 0..) |lc, i| {
            const first = lc.chunk.proto.id;
            if (id >= first and id - first < lc.chunk.proto_count) return i;
        }
        return null;
    }

    pub fn appendLoadedChunk(self: *Vm, lc: LoadedChunk) !void {
        try self.loaded_chunks.append(self.gpa, lc);
        rootProtoConsts(lc.chunk.proto, {}, pinHeader);
    }

    /// Take ownership of the root program a keyframe restore recompiled.
    /// Its literals are not pinned: as in the VM it was captured from, the
    /// closures over it keep them alive.
    pub fn adoptRootChunk(self: *Vm, lc: LoadedChunk) void {
        std.debug.assert(self.root_chunk == null);
        self.root_chunk = lc;
    }

    /// Doc 73: the proto a native-body coroutine's frame runs
    /// (`function(f, ...) return f(...) end`), with the reserved id
    /// `coroutine.native_body_proto_id`. Compiled once per VM, the same in
    /// every VM, so a keyframe names it by id.
    pub fn nativeBodyProto(self: *Vm) Error!*const Proto {
        if (self.native_body_chunk) |c| return c.proto.protos[0];
        const parser = @import("parser.zig");
        const diag = @import("diag.zig");
        var diags = diag.Diagnostics.init(self.gpa);
        defer diags.deinit();
        var tree = parser.parse(self.gpa, coroutine.native_body_source, &diags) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // a constant source that parses
        };
        defer tree.deinit();
        std.debug.assert(!diags.hasErrors());
        const before = self.heap.next_obj_id;
        const chunk = compiler.compileWithOptions(self.gpa, self.heap, coroutine.native_body_source, tree.root, &diags, .{
            .id_base = coroutine.native_body_proto_id - 1,
            .chunk_name = "=[C]",
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // a constant source that compiles
        };
        std.debug.assert(!diags.hasErrors() and self.heap.next_obj_id == before);
        self.native_body_chunk = chunk;
        const proto = chunk.proto.protos[0];
        std.debug.assert(proto.id == coroutine.native_body_proto_id);
        return proto;
    }

    /// Whether frame `idx` is a native-body coroutine's (`nativeBodyProto`):
    /// to Lua that frame is the native itself, a C level with no location.
    pub fn isNativeBodyFrame(self: *const Vm, idx: usize) bool {
        return self.frames[idx].closure.proto.id == coroutine.native_body_proto_id;
    }

    /// The task library's chunk name: how its rows and messages name it.
    pub const task_chunk_name = "=[task]";
    const task_source = @embedFile("stdlib/task.lua");
    /// `task_lib`'s functions by index (`stdlib/task.lua`'s return):
    /// the intrinsics' first, in `ast.Intrinsic` order, then the drain,
    /// then the host's.
    pub const TaskFn = enum(u8) { spawn = 1, wait, drain, pending, settle, tick, result, call, enter };
    comptime {
        std.debug.assert(@backingInt(TaskFn.spawn) == @backingInt(ast.Intrinsic.task_spawn) + 1);
        std.debug.assert(@backingInt(TaskFn.wait) == @backingInt(ast.Intrinsic.task_await) + 1);
        std.debug.assert(@backingInt(TaskFn.drain) == @typeInfo(ast.Intrinsic).@"enum".field_names.len + 1);
    }
    const task_drain_index = @backingInt(TaskFn.drain);

    /// The task library's function `f`, loading the library if need be.
    pub fn taskFn(self: *Vm, f: TaskFn) Error!Value {
        const lib = try self.taskLib();
        return lib.get(Value.int(@backingInt(f)));
    }

    /// Doc 73 §7: the task library, compiled and run the first time a
    /// program uses it. The chunk gets fresh copies of the natives it
    /// uses, so rebinding a global can't change what it calls; it is a
    /// loaded chunk, so a keyframe restore recompiles it.
    pub fn taskLib(self: *Vm) Error!*table.Table {
        if (self.task_lib) |t| return t;
        return self.loadTaskLib();
    }

    fn loadTaskLib(self: *Vm) Error!*table.Table {
        @branchHint(.cold);
        var chunk_out: [2]Value = undefined;
        const n = stdload.compileToClosure(self, task_source, task_chunk_name, pkg_map.project_owner, &chunk_out) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // a constant source that compiles
        };
        std.debug.assert(n == 1);
        const last = self.loaded_chunks.items.len - 1;
        markSystem(@constCast(self.loaded_chunks.items[last].chunk.proto));
        const names = .{ "coroutine.create", "coroutine.resume", "coroutine.yield", "coroutine.running", "coroutine.status", "coroutine.close", "error", "select", "table.unpack", "type", "rawget", "task.host_wait" };
        var args: [names.len]Value = undefined;
        // No safepoint until `callValue` has them in its window.
        inline for (names, &args) |name, *arg| arg.* = Value.heap(&(try self.heap.newNativeFrom(templateOf(name))).header);
        var out: [1]Value = undefined;
        _ = try self.callValue(chunk_out[0], &args, &out);
        const lib = table.Table.fromHeader(out[0].asHeap());
        self.task_lib = lib;
        return lib;
    }

    /// Flag `proto` and every proto nested in it as the task library's.
    pub fn markSystem(proto: *Proto) void {
        proto.system = true;
        for (proto.protos) |child| markSystem(@constCast(child));
    }

    /// Whether `cl` is the task library's drain function, which the main
    /// stack's bottom frame runs once the main chunk has returned.
    fn isTaskDrain(self: *const Vm, cl: *const Closure) bool {
        const lib = self.task_lib orelse return false;
        const v = lib.get(Value.int(task_drain_index));
        return v.isHeap() and v.asHeap() == &cl.header;
    }

    /// Doc 73 §7: run the ready tasks after the main chunk returned
    /// `fr`, as the main stack's bottom frame, so a step debugger can stop
    /// in them as in the main chunk. Drain returns the chunk's results,
    /// which it takes packed in a table.
    fn startTaskDrain(self: *Vm, fr: FrameResult) Error!ExecOutcome {
        const lib = self.task_lib.?;
        const drain = Closure.fromHeader(lib.get(Value.int(task_drain_index)).asHeap());
        const results = try self.heap.newTable();
        var i: u16 = 0;
        while (i < fr.count) : (i += 1) try results.set(self.gpa, Value.int(@as(i64, i) + 1), self.regGet(@as(usize, fr.reg) + i));
        try results.set(self.gpa, try self.heap.internValue("n"), Value.int(fr.count));
        const nreg = drain.proto.num_registers;
        if (nreg > self.regCapacity()) return Error.StackOverflow;
        self.fillNil(0, nreg);
        self.regSet(0, Value.heap(&results.header));
        try self.pushFrame(drain, 0, 0, 0);
        return self.execWith(1, null) catch |err| return self.closeUncaught(err);
    }

    pub fn init(gpa: std.mem.Allocator) Error!Vm {
        var vm = try initBare(gpa);
        errdefer gpa.free(vm.tags);
        errdefer gpa.free(vm.payloads);
        errdefer gpa.free(vm.boundary_scratch);
        errdefer vm.heap.deinit();
        // The globals table lives on the heap like any other table (id 0), then
        // the base library installs (the `print` native + its interned name).
        vm.globals = try vm.heap.newTable();
        // Doc 43 §3.2 (P0b): hand the recorder the globals table's header so it can
        // recognise a store into `_G` and keep it from staling a global snapshot.
        vm.trace.rec_globals_header = &vm.globals.header;
        try vm.installBaseLib();
        try vm.initMetatableSupport();
        try vm.initIoStreams();
        return vm;
    }

    /// The file metatable and the output streams every VM has (doc 65 §4.1):
    /// `io.stdout`, `io.stderr`, and stdout as the default output. Their
    /// writes go to the VM's output seam (`out`/`err`), never the host, so
    /// they need no system group. stdin arrives with the `stdio` group
    /// (`enableSystem`).
    fn initIoStreams(self: *Vm) Error!void {
        const methods = try self.getOrCreateModuleTable(stdio.methods_module);
        const fmt = try self.heap.newTable();
        try fmt.set(self.gpa, self.mm.index, Value.heap(&methods.header));
        try fmt.set(self.gpa, try self.heap.internValue("__name"), try self.heap.internValue("FILE*"));
        try fmt.set(self.gpa, self.mm.close, self.libNative(.io_file_close));
        self.file_metatable = fmt;
        const out = try self.newStdStream(system.stdout_id, .stdout, .write, "stdout");
        _ = try self.newStdStream(system.stderr_id, .stderr, .write, "stderr");
        self.io_output = out;
    }

    /// A standard stream's handle, set as `io.<field>`.
    fn newStdStream(self: *Vm, id: system.FileId, kind: File.Kind, mode: @FieldType(system.OpenMode, "kind"), field: []const u8) Error!*File {
        const f = try self.heap.newFile(id, kind, .{ .kind = mode }, "");
        const io_mod = try self.getOrCreateModuleTable("io");
        try io_mod.set(self.gpa, try self.heap.internValue(field), Value.heap(&f.header));
        return f;
    }

    /// Build the metamethod-name string cache and the shared string metatable.
    /// Split out of `init` so the keyframe restorer can rebuild the *same*
    /// runtime-derived state after it reseeds the heap (the names re-intern to
    /// the already-present ids; the string metatable is rebound to its restored
    /// table). Idempotent w.r.t. interning — `internValue` returns the existing
    /// string when the bytes are already present.
    /// Intern every `"__<field>"` metamethod name into `self.mm`. Idempotent
    /// (`internValue` returns the existing string), so both `init` and the
    /// keyframe restorer can call it — restore re-interns to the already-present
    /// ids. Single source of truth for the name set: one `inline for` over the
    /// `MetamethodNames` fields, so adding a metamethod needs no edit here.
    pub fn internMetamethodNames(self: *Vm) std.mem.Allocator.Error!void {
        inline for (@typeInfo(MetamethodNames).@"struct".field_names) |name| {
            @field(self.mm, name) = try self.heap.internValue("__" ++ name);
        }
        // The `type` result names ride along: the same idempotent interning,
        // so the keyframe restorer re-derives them too.
        inline for (@typeInfo(Value.TypeName).@"enum".field_names, 0..) |name, i| {
            self.type_names[i] = try self.heap.internValue(name);
        }
        self.subtype_names = .{ try self.heap.internValue("integer"), try self.heap.internValue("float") };
        self.heap.mm_tostring = self.mm.tostring;
    }

    /// `type(v)`'s result: the cached interned name, or a fresh intern in a
    /// bare VM (no cache).
    pub fn typeNameValue(self: *Vm, v: Value) std.mem.Allocator.Error!Value {
        const cached = self.type_names[@backingInt(v.typeNameId())];
        if (!cached.isNil()) return cached;
        return self.heap.internValue(v.typeName());
    }

    fn initMetatableSupport(self: *Vm) Error!void {
        try self.internMetamethodNames();
        // The shared string metatable: `__index` → the `string` module table, so
        // `s:method(...)` (compiled as `get_index` + `call` with `self`) resolves
        // `method` through the string library. Built only when the string module
        // exists (it always does after `installBaseLib`).
        const string_mod = try self.getOrCreateModuleTable("string");
        const smt = try self.heap.newTable();
        try smt.set(self.gpa, self.mm.index, Value.heap(&string_mod.header));
        self.string_metatable = smt;
        self.heap.string_metatable = &smt.header;
    }

    /// Build a VM with **no seeded heap**: an empty heap (`next_obj_id == 0`, no
    /// globals, no natives, empty interned map), an allocated register stack, and
    /// trace state — but `globals` left `undefined`. This is the substrate the
    /// keyframe restorer (`keyframeser.restoreSnapshot`) builds on: it rebuilds
    /// the globals table and the natives from the snapshot with their *original*
    /// ids, which a normally-seeded `init` would pre-occupy. `init` is exactly
    /// `initBare` + globals + base lib, so its observable behaviour (ids 0/1/2 for
    /// globals / `print` native / `"print"` string) is unchanged. The caller MUST
    /// assign `globals` before using the VM. Only fails on allocation (the stack),
    /// so the narrow error set lets the keyframe restorer keep a tight `RestoreError`.
    /// Doc 54 P0: the `Vm`/`CallFrame` offset descriptor for inline native
    /// frame motion (see `trace_code.FrameMotionAbi`). Computed here — the
    /// one module that can name every involved type — entirely at comptime,
    /// so a layout change recomputes it on the next build. The width asserts
    /// pin every field size the emitted store/compare forms assume (a dword
    /// depth store against a widened `depth` would silently corrupt the
    /// neighbouring field — Z-1: fail the build instead).
    const frame_motion_abi: trace.FrameMotionAbi = blk: {
        const TraceState = trace.TraceState;
        const RegionPolicy = @FieldType(TraceState, "region_policy");
        const RegionContext = trace.RegionContext;
        // Pinned widths (one per emitted access form). Only the x86-64 emitter
        // consumes this descriptor; on any other target (wasm32, where pointers
        // and usizes are 4 bytes) native codegen is `UnsupportedTarget`, so the
        // widths are pinned only where they are load-bearing.
        if (nativegen.is_x64_linux) {
            std.debug.assert(@sizeOf(@FieldType(Vm, "depth")) == 4); // dword load/store + dword wall cmp
            std.debug.assert(@sizeOf(@FieldType(Vm, "stack_top")) == 8);
            std.debug.assert(@sizeOf(@FieldType(Vm, "next_call_seq")) == 8); // qword cmp -1 wall
            std.debug.assert(@sizeOf(@FieldType(RegionContext, "depth")) == 4);
            std.debug.assert(@sizeOf(@FieldType(RegionContext, "call_seq")) == 8);
            std.debug.assert(@sizeOf(@FieldType(RegionPolicy, "region_context_valid")) == 1);
            std.debug.assert(@sizeOf(@FieldType(TraceState, "tick")) == 8);
            std.debug.assert(@sizeOf(@FieldType(TraceState, "self_call_pushes")) == 8);
            std.debug.assert(@sizeOf(@FieldType(TraceState, "self_ret_pops")) == 8);
            std.debug.assert(@sizeOf(@FieldType(Vm, "open_upvalue_ceiling")) == 8); // qword cmp vs popped base
            std.debug.assert(@sizeOf(@FieldType(CallFrame, "closure")) == 8);
            std.debug.assert(@sizeOf(@FieldType(CallFrame, "call_seq")) == 8);
            std.debug.assert(@sizeOf(@FieldType(CallFrame, "base")) == 8);
            std.debug.assert(@sizeOf(@FieldType(CallFrame, "pc")) == 8); // qword imm32 store (pc always < 2³¹)
            std.debug.assert(@sizeOf(@FieldType(CallFrame, "ret_dest")) == 2); // word store
            std.debug.assert(@sizeOf(@FieldType(CallFrame, "ret_count")) == 2);
            std.debug.assert(@sizeOf(@FieldType(CallFrame, "varargs_base")) == 8);
            std.debug.assert(@sizeOf(@FieldType(CallFrame, "varargs_count")) == 8);
            std.debug.assert(@sizeOf(@FieldType(CallFrame, "code_cache_gen")) == 8); // qword -1 = CODE_CACHE_GEN_INVALID
        }
        const trace_off = @offsetOf(Vm, "trace");
        const policy_off = trace_off + @offsetOf(TraceState, "region_policy");
        const rctx_off = policy_off + @offsetOf(RegionPolicy, "region_context");
        break :blk .{
            .vm_depth_off = @offsetOf(Vm, "depth"),
            .vm_stack_top_off = @offsetOf(Vm, "stack_top"),
            .vm_frames_off = @offsetOf(Vm, "frames"),
            .vm_next_call_seq_off = @offsetOf(Vm, "next_call_seq"),
            .vm_region_depth_off = rctx_off + @offsetOf(RegionContext, "depth"),
            .vm_region_call_seq_off = rctx_off + @offsetOf(RegionContext, "call_seq"),
            .vm_region_valid_off = policy_off + @offsetOf(RegionPolicy, "region_context_valid"),
            .vm_tick_off = trace_off + @offsetOf(TraceState, "tick"),
            .vm_self_call_pushes_off = trace_off + @offsetOf(TraceState, "self_call_pushes"),
            .vm_self_ret_pops_off = trace_off + @offsetOf(TraceState, "self_ret_pops"),
            .vm_open_upvalue_ceiling_off = @offsetOf(Vm, "open_upvalue_ceiling"),
            .vm_reg_top_off = @offsetOf(Vm, "reg_top"),
            .vm_reg_top_pending_off = @offsetOf(Vm, "reg_top_pending"),
            .frame_size = @sizeOf(CallFrame),
            .frame_closure_off = @offsetOf(CallFrame, "closure"),
            .frame_call_seq_off = @offsetOf(CallFrame, "call_seq"),
            .frame_base_off = @offsetOf(CallFrame, "base"),
            .frame_pc_off = @offsetOf(CallFrame, "pc"),
            .frame_ret_dest_off = @offsetOf(CallFrame, "ret_dest"),
            .frame_ret_count_off = @offsetOf(CallFrame, "ret_count"),
            .frame_varargs_base_off = @offsetOf(CallFrame, "varargs_base"),
            .frame_varargs_count_off = @offsetOf(CallFrame, "varargs_count"),
            .frame_code_cache_gen_off = @offsetOf(CallFrame, "code_cache_gen"),
            .frame_in_flight_off = @offsetOf(CallFrame, "in_flight"),
            .closure_proto_off = @offsetOf(function.Closure, "proto"),
            .max_call_depth = max_call_depth,
        };
    };

    pub fn initBare(gpa: std.mem.Allocator) std.mem.Allocator.Error!Vm {
        const main_stack = try coroutine.Stack.init(gpa);
        errdefer main_stack.deinit(gpa);
        const gc_keep = try gpa.alloc(u64, total_stack_slots / 64);
        errdefer gpa.free(gc_keep);
        // Stable-address heap (see the `heap` field doc): native pages bake
        // pointers to its collection counters, so it cannot live inside the
        // movable `Vm` by value.
        const heap = try gpa.create(gc.Heap);
        errdefer gpa.destroy(heap);
        heap.* = gc.Heap.init(gpa);
        heap.thread_ops = &coroutine.thread_ops;
        const effect_log = try gpa.create(EffectLog);
        errdefer gpa.destroy(effect_log);
        effect_log.* = .{};
        var vm = Vm{
            .gpa = gpa,
            .heap = heap,
            .effect_log = effect_log,
            .globals = undefined,
            .main_stack = main_stack,
            .tags = main_stack.tags,
            .payloads = main_stack.payloads,
            .boundary_scratch = main_stack.boundary_scratch,
            .gc_keep = gc_keep,
            .frames = main_stack.frames,
            .trace = trace.TraceState.init(gpa),
        };
        // Registry allocates a stable context; no pointer into movable Vm storage.
        try vm.trace.registry.createSeedContext(.{
            .seed_fn = &nativeSeedFn,
            .seed_tier1a_fn = &nativeSeedTier1aFn,
            .inline_seed_ok = true,
            // Doc 54 P1: the structural-invariant assert callout exists only
            // in -Djit-debug builds; normal builds emit no callout at all.
            .frame_motion_assert_fn = if (@import("jitdbg.zig").enabled) &nativeFrameMotionAssert else null,
            .host_call_fn = &nativeHostCallFn,
            .frame_abi = frame_motion_abi,
        });
        // Doc 24 D5: the stable mutable heap channel for allocating traces
        // (tier-1a `.alloc` arms + tier-1b baked callouts). Safe to store once
        // because `heap` is a stable gpa allocation, unlike `&vm.heap`-style
        // interior pointers into the movable Vm.
        vm.trace.exec_heap = heap;
        return vm;
    }

    /// Record into and replay from `log` instead of this VM's own log, which
    /// is freed (doc 86 §6.1: a debug session's live VM and its scratch VMs
    /// share the session's log). `log` must outlive the VM, grows with this
    /// VM's allocator, and is not freed with it. `effect_cursor` is left as
    /// it is: a restore or the session sets it.
    pub fn shareEffectLog(self: *Vm, log: *EffectLog) void {
        if (self.effect_log_owned) {
            self.effect_log.deinit(self.gpa);
            self.gpa.destroy(self.effect_log);
        }
        self.effect_log = log;
        self.effect_log_owned = false;
    }

    /// An unrecordable native's entry (doc 86 §6.2). Without a debug session
    /// that allows it, the call is refused (`ProcNotRecordable`). With one it
    /// runs live: the VM's effect mode is `off` until `Barrier.end`, so the
    /// call neither reads nor writes the log, and the session is told so it
    /// can start history afresh after the call.
    pub fn beginBarrier(self: *Vm) Error!Barrier {
        const dbg = self.debug orelse return Error.ProcNotRecordable;
        const f = dbg.barrier orelse return Error.ProcNotRecordable;
        try f(dbg.ctx, self);
        const saved = self.effect_mode;
        self.effect_mode = .off;
        return .{ .vm = self, .mode = saved };
    }

    /// Give this VM a log of its own again, after `shareEffectLog`: the
    /// shared one is left as it is, and its entries are not carried over.
    pub fn unshareEffectLog(self: *Vm) std.mem.Allocator.Error!void {
        if (self.effect_log_owned) return;
        const own = try self.gpa.create(EffectLog);
        own.* = .{};
        self.effect_log = own;
        self.effect_log_owned = true;
        self.effect_cursor = 0;
    }

    /// Frees the heap (and every object on it, including globals) and the
    /// register stack. Any `Value` returned by `run` that is a heap reference
    /// dangles after this — inspect results first.
    pub fn deinit(self: *Vm) void {
        // Dropped while a coroutine runs (stopped inside one, doc 73): the
        // coroutine gets its stack's state back and the VM the main stack's,
        // so the heap frees the one and this the other.
        if (self.current) |t| {
            coroutine.save(self, &t.saved);
            coroutine.load(self, &self.main_saved);
            self.current = null;
        }
        self.clearUncaughtFault();
        self.pkg_resolved.deinit(self.gpa);
        if (self.pkg_map_owned) |*pm| pm.deinit();
        self.trace.deinit();
        self.open_upvalues.deinit(self.gpa);
        if (self.effect_log_owned) {
            self.effect_log.deinit(self.gpa);
            self.gpa.destroy(self.effect_log);
        }
        self.io_scratch.deinit(self.gpa);
        self.safepoint_lines.deinit(self.gpa);
        for (self.loaded_chunks.items) |*lc| {
            lc.chunk.deinit();
            self.gpa.free(lc.source);
        }
        self.loaded_chunks.deinit(self.gpa);
        if (self.root_chunk) |*rc| {
            rc.chunk.deinit();
            self.gpa.free(rc.source);
        }
        if (self.native_body_chunk) |*c| c.deinit();
        // Borrows only — free the list, never the borrowed chunks (the host owns
        // those and must have released them before its own `Chunk.deinit`).
        self.retained_chunks.deinit(self.gpa);
        self.host_refs.deinit(self.gpa);
        self.host_ref_free_list.deinit(self.gpa);
        self.parked_results.deinit(self.gpa);
        self.heap.deinit();
        self.gpa.destroy(self.heap);
        self.main_stack.deinit(self.gpa);
        self.gpa.free(self.gc_keep);
        self.gpa.free(self.host_out);
    }

    // ---- register-file storage seam (SoA flip, docs/design/09) --------------
    // Every per-slot read/write of the register stack goes through these
    // accessors (absolute index) or a `RegWindow` (frame-relative). Phase 2: the
    // backing is struct-of-arrays (`tags` + `payloads`); these gather/scatter the
    // two lanes with raw payload bits (no recanonicalization). `inline`, so the
    // cold consumers compile to the same two natural-stride loads/stores.

    /// Read the register at absolute stack index `i` (gather both lanes).
    pub inline fn regGet(self: *const Vm, i: usize) Value {
        return .{ .tag = @fromBackingInt(@intCast(self.tags[i])), .payload = .{ .bits = self.payloads[i] } };
    }

    /// Write the register at absolute stack index `i` (scatter both lanes; raw
    /// payload bits).
    pub inline fn regSet(self: *Vm, i: usize, v: Value) void {
        self.tags[i] = @backingInt(v.tag);
        self.payloads[i] = v.payload.bits;
    }

    /// Active register-slot capacity of the running stack (normal `stack_slots`,
    /// or `error_reg_limit` inside `enterErrorLimits`).
    pub inline fn regCapacity(self: *const Vm) usize {
        return self.reg_limit;
    }

    /// Active call-depth capacity of the running stack (normal `max_call_depth`,
    /// or `max_error_call_depth` inside `enterErrorLimits`).
    pub inline fn depthLimit(self: *const Vm) u32 {
        return self.depth_limit;
    }

    /// Doc 89 §6.12: the room `guard_room` checks for a trace entered on a
    /// frame based at `base` — stays capped at `max_call_depth` / `stack_slots`
    /// so traces decline to tier 0 inside error slack (doc 76 §6.5).
    pub fn roomAt(self: *const Vm, base: usize) irinterp.ExecCtx.Room {
        return .{ .depth_left = max_call_depth -| self.depth, .slots_left = stack_slots -| base };
    }

    /// Nil-fill `count` registers starting at absolute index `from` — set the tag
    /// lane to nil and zero the payload lane (mirrors `Value.nil()` exactly so a
    /// gathered slot is byte-identical to the AoS layout).
    pub inline fn fillNil(self: *Vm, from: usize, count: usize) void {
        @memset(self.tags[from .. from + count], @backingInt(value.Tag.nil));
        @memset(self.payloads[from .. from + count], 0);
    }

    /// A frame-relative window over `count` registers based at absolute `base`
    /// (`R[slot]` == register `base + slot`). The per-frame consumers (the hot
    /// tier-0 arms, the trace recorder, `irinterp`) take one of these.
    pub inline fn frameWindow(self: *Vm, base: usize, count: usize) RegWindow {
        return RegWindow.of(self.tags[base .. base + count], self.payloads[base .. base + count]);
    }

    /// Cross-frame tracing cluster sub-lever 1: seed a trace's synthetic
    /// upvalue/global inputs and return the executor `RegWindow` widened to cover
    /// them, or `null` if the widened window would overflow the register stack
    /// (decline the entry → tier-0 owns the loop). An input-free trace returns the
    /// caller's narrow window unchanged (the common case, no allocation/seeding).
    ///
    /// Each input is loop-invariant for the traced region, so it is re-resolved and
    /// re-seeded on *every* entry (`upvalGet`/`globals.get`, against the anchor
    /// frame's `closure`/`proto` — the recorder only ever snapshots anchor-frame
    /// reads). The synthetic slots live in the dead scratch above the anchor frame
    /// window (`[base+num_registers, …)`), which holds no live child frame at a
    /// loop back-edge entry, so writing them clobbers nothing tier-0 will read. The
    /// trace's `slot_load`s read them back; a `guard_func` (or a downstream type
    /// guard) deopts if the snapshot changed since recording.
    ///
    /// `native_eligible` (caller pre-set to `true`) is cleared iff a `hash_cell`
    /// seed (H1, doc 11 §5) fails to resolve/validate at this entry — the value
    /// isn't a table, the constant key is absent, or the recorded population
    /// changed. A metatable is the trace's `guard_table`'s business (doc 77
    /// §4.1), not the seed's. The caller then runs this entry on **tier-1a**
    /// instead of native: the oracle re-derives the cell from `href`'s operands and side-exits
    /// at the same `guard_table`/`guard_hash` native would have, so the outcome is
    /// byte-identical (zero-iteration exit → tier-0 re-runs). `upvalue`/`global`
    /// seeds never touch it (their staleness is caught by an ordinary guard on the
    /// trace, not at seed time).
    const SeedInputsResult = union(enum) {
        ok: RegWindow,
        decline: DeclineReason,
    };

    fn seedTraceInputs(self: *Vm, ct: *const trace.TraceCode, base: usize, closure: *const function.Closure, proto: *const Proto, narrow: RegWindow, native_eligible: *bool) SeedInputsResult {
        if (ct.inputs.len == 0) return .{ .ok = narrow };
        var count: usize = ct.entryWindow();
        for (ct.inputs) |seed| count = @max(count, @as(usize, seed.slot) + 1);
        if (base + count > stack_slots) return .{ .decline = .capacity };
        for (ct.inputs) |seed| {
            // Doc 43 P5: an `upvalue_cell` seed resolves `&cell.loc.closed` (a
            // `*Value`) — writer paths stash it raw (tagged `.int`, the
            // hash_cell discipline), verifier paths re-resolve and must AGREE
            // with the writer's slot, re-proving the record-time alias class.
            // ANY failure (open/missing cell, non-function callee, verifier
            // mismatch) declines the whole candidate to tier-0 (`return null`
            // → `.next_candidate`): `uref` has no operands to re-derive the
            // cell from, so — unlike `hash_cell` — no tier-1a downgrade
            // exists. Earlier seeds may already have written their (dead
            // scratch) slots; that is harmless, nothing runs this trace.
            if (seed.kind == .upvalue_cell) {
                const bits = self.resolveUpvalueCellBits(base, closure, seed) orelse
                    return .{ .decline = .mismatch };
                if (seed.verify) {
                    if (self.regGet(base + seed.slot).payload.bits != bits)
                        return .{ .decline = .mismatch };
                } else {
                    self.regSet(base + seed.slot, Value{ .tag = .int, .payload = .{ .bits = bits } });
                }
                continue;
            }
            // Doc 53: validation-only — re-prove the open-cell↔anchor-slot
            // relation for the canonicalized upvalue read; any failure declines
            // the whole candidate (same grammar as `upvalue_cell`, same reason:
            // nothing to re-derive from).
            if (seed.kind == .upvalue_slot_alias) {
                if (!self.upvalueSlotAliasOk(base, seed))
                    return .{ .decline = .mismatch };
                continue;
            }
            const v = switch (seed.kind) {
                .upvalue_cell, .upvalue_slot_alias => unreachable, // handled above
                .upvalue => blk: {
                    const cell = closure.upvalues[seed.source];
                    if (ct.glue != null) {
                        if (self.cellOpenAtOrAbove(cell, base))
                            return .{ .decline = .mismatch };
                    } else if (std.debug.runtime_safety) {
                        std.debug.assert(!self.cellOpenAtOrAbove(cell, base));
                    }
                    break :blk cell.get();
                },
                .caller_upvalue => blk: {
                    if (self.depth <= seed.caller_depth) break :blk Value.nil();
                    const cell = self.frames[self.depth - 1 - seed.caller_depth].closure.upvalues[seed.source];
                    if (self.cellOpenAtOrAbove(cell, base))
                        return .{ .decline = .mismatch };
                    break :blk cell.get();
                },
                .lib_native => if (seed.source < self.lib_natives.len) (if (self.lib_natives[seed.source]) |n| Value.heap(&n.header) else Value.nil()) else Value.nil(),
                .string_metatable => if (self.string_metatable) |smt| Value.heap(&smt.header) else Value.nil(),
                .global => self.seedGlobal(proto.constants[seed.source]),
                .hash_cell => blk: {
                    // Resolve the loop-invariant value-cell pointer and stash it raw
                    // for the native prologue (`[rsi + slot*8]`). Validate exactly the
                    // oracle's per-iteration `guard_hash`: key present, population
                    // unchanged (the metatable is `guard_table`'s, doc 77 §4.1). A
                    // `0` result means "ineligible" — a real
                    // cell pointer is never null — so native declines and tier-1a owns
                    // this entry. The slot is tagged `.int` so the raw pointer is never
                    // mistaken for a `GcHeader` by a GC scan of this dead scratch.
                    const cell_bits = seedHashCell(self.regGet(base + seed.table_reg), ct.consts[seed.source], seed.expected_count);
                    if (cell_bits == 0) native_eligible.* = false;
                    break :blk Value{ .tag = .int, .payload = .{ .bits = cell_bits } };
                },
                // Doc 36: resolve a callee's upvalue by reading the callee closure
                // from its slab slot (already seeded earlier in this loop — ordering
                // guaranteed by append order) and then resolving its upvalue.
                // Defensive: the callee slot might hold a non-function between entries
                // (guard_func fires AFTER seeding). Seed nil and let the guard deopt.
                .callee_upvalue => blk: {
                    const callee_val = self.regGet(base + seed.callee_slot);
                    if (!callee_val.isHeap() or callee_val.heapType() != .function) break :blk Value.nil();
                    const callee_cl = function.Closure.fromHeader(callee_val.asHeap());
                    if (seed.source >= callee_cl.upvalues.len) break :blk Value.nil();
                    const cell = callee_cl.upvalues[seed.source];
                    if (self.cellOpenAtOrAbove(cell, base))
                        return .{ .decline = .mismatch };
                    break :blk cell.get();
                },
                // Doc 43 P4: a global read inside an inlined callee — the name
                // was copied into the TRACE's const pool at record time (the
                // hash_cell precedent), so resolution is proto-free.
                .callee_global => self.seedGlobal(ct.consts[seed.source]),
                // Doc 81 §7: the globals table a recorded `set_global` roots on.
                .globals => Value.heap(&self.globals.header),
                // Doc 89 §6.19 E3: the staged closure of a frame it starts in.
                .entry_closure => Value.heap(@ptrFromInt(self.trace.exit_frames.closures[seed.source])),
            };
            self.regSet(base + seed.slot, v);
        }
        if (ct.upvalue_disjoint_check and !self.upvalueClassesDisjoint(base, closure, ct))
            return .{ .decline = .mismatch };
        return .{ .ok = self.frameWindow(base, count) };
    }

    /// True iff `cell` is currently open on the RUNNING stack at or above
    /// `min_slot` (`seed_base` — the lowest slot the trace may write or alias).
    /// A snapshot seed (`.upvalue`, `.caller_upvalue`, `.callee_upvalue`) must
    /// decline when true, because trace execution (including inlined or glue
    /// frames) can mutate `min_slot..` after entry seeding and stale the
    /// snapshot. Open cells on other coroutines or below `min_slot` stay valid.
    inline fn cellOpenAtOrAbove(self: *const Vm, cell: *const function.Upvalue, min_slot: usize) bool {
        const running: ?*object.GcHeader = if (self.current) |t| &t.header else null;
        return switch (cell.loc) {
            .open => |idx| cell.owner == running and idx >= min_slot,
            .closed => false,
        };
    }

    /// Doc 43 P5: resolve one `upvalue_cell` access path to the raw address of
    /// the closed cell's owned `Value` (`&cell.loc.closed`), or null when the
    /// path no longer resolves (callee slot not a function, upvalue index out
    /// of range, or the cell is OPEN — v1 records closed cells only; a cell
    /// can never re-open, so a successful resolution is stable for the whole
    /// episode and needs no per-iteration guard). Shared by all three seeding
    /// twins so their validation is byte-identical.
    /// Doc 53: validate one `upvalue_slot_alias` seed — the recorder
    /// canonicalized an inlined callee's OPEN-upvalue read to the aliased
    /// anchor slot's SSA value, and this re-proves the relation for the
    /// closure the trace will actually call: the value in `callee_slot` is a
    /// function closure whose `upvalues[source]` is OPEN over exactly
    /// `base + seed.slot`. `guard_func` pins only proto id, so a same-proto
    /// closure from another live activation (aliasing a different frame's
    /// slot) must be refused here — this is mahina's per-entry flavor of
    /// LuaJIT `rec_upvalue`'s `REF_BASE` relation guard. Validation-only (no
    /// slab write); shared by all three seeding twins so the check is
    /// byte-identical. False → decline the WHOLE candidate to tier-0 (the
    /// `upvalue_cell` grammar — the canonicalized slot read has nothing to
    /// re-derive from, so no tier-1a downgrade exists). Doc 73: an open
    /// cell's index is a slot of its owner's stack, so the cell must belong
    /// to the running one.
    fn upvalueSlotAliasOk(self: *const Vm, base: usize, seed: trace.InputSeed) bool {
        const cv = self.regGet(base + seed.callee_slot);
        if (!cv.isHeap() or cv.heapType() != .function) return false;
        const cl = function.Closure.fromHeader(cv.asHeap());
        if (seed.source >= cl.upvalues.len) return false;
        const cell = cl.upvalues[seed.source];
        const running: ?*object.GcHeader = if (self.current) |t| &t.header else null;
        return switch (cell.loc) {
            .open => |idx| idx == base + seed.slot and cell.owner == running,
            .closed => false,
        };
    }

    fn resolveUpvalueCellBits(self: *const Vm, base: usize, closure: *const function.Closure, seed: trace.InputSeed) ?u64 {
        const cl: *const function.Closure = blk: {
            if (seed.callee_slot == trace.UPVALUE_CELL_ANCHOR) break :blk closure;
            const cv = self.regGet(base + seed.callee_slot);
            if (!cv.isHeap() or cv.heapType() != .function) return null;
            break :blk function.Closure.fromHeader(cv.asHeap());
        };
        if (seed.source >= cl.upvalues.len) return null;
        const cell = cl.upvalues[seed.source];
        return switch (cell.loc) {
            .open => null,
            .closed => |*v| @intFromPtr(v),
        };
    }

    /// Doc 43 P5 (amended 2026-11-12): re-prove the record-time NO-alias
    /// relations of the trace's upvalue alias classes, the counterpart of the
    /// verifier seeds' MUST-alias proof. The recorder keys a class on the
    /// observed cell, so two classes, or a class and an upvalue snapshot
    /// (`.upvalue`/`.callee_upvalue`), were distinct cells at record time,
    /// and two things rely on it: a read of one class never forwards from a
    /// pending store to another (`forwardPendingUload`), and no snapshot
    /// reads a cell the trace writes (`snapshot_read_cells`). The paths are
    /// resolved afresh at each entry, so a same-proto closure in a callee
    /// slot can reach another class's cell; the candidate then declines, as
    /// a verifier mismatch does. Called after the seed loop, so every writer
    /// and callee slot is already in place. Pure reads; O(classes × upvalue
    /// seeds), and only for a trace whose finalize set
    /// `upvalue_disjoint_check` (a class and a second upvalue seed).
    fn upvalueClassesDisjoint(self: *const Vm, base: usize, closure: *const function.Closure, ct: *const trace.TraceCode) bool {
        for (ct.inputs, 0..) |w, i| {
            if (w.kind != .upvalue_cell or w.verify) continue;
            const bits = self.regGet(base + w.slot).payload.bits;
            for (ct.inputs, 0..) |s, j| {
                const other: u64 = switch (s.kind) {
                    // Each pair of writers once; a verifier agrees with its own.
                    .upvalue_cell => if (s.verify or j <= i) continue else self.regGet(base + s.slot).payload.bits,
                    .upvalue => self.resolveUpvalueCellBits(base, closure, .{
                        .kind = .upvalue_cell,
                        .source = s.source,
                        .slot = s.slot,
                        .callee_slot = trace.UPVALUE_CELL_ANCHOR,
                    }) orelse continue,
                    // An open cell is never a class's (classes are closed), and
                    // a non-function callee is the callee guard's to exit on.
                    .callee_upvalue => self.resolveUpvalueCellBits(base, closure, s) orelse continue,
                    .caller_upvalue => blk: {
                        if (self.depth <= s.caller_depth) continue;
                        const parent_cl = self.frames[self.depth - 1 - s.caller_depth].closure;
                        if (s.source >= parent_cl.upvalues.len) continue;
                        break :blk switch (parent_cl.upvalues[s.source].loc) {
                            .open => continue,
                            .closed => |*v| @intFromPtr(v),
                        };
                    },
                    else => continue,
                };
                if (other == bits) return false;
            }
        }
        return true;
    }

    /// Doc 22 §B.2: the C-ABI seeding twin of `seedTraceInputs`, installed once
    /// into `NativeSeedCtx.seed_fn` at VM init. Called from a seeded page's
    /// entry prologue (B-ii) and from `driveChain`'s tier-1a seeding (B-iii),
    /// where no `*Vm` argument exists — everything comes through the ctx the VM
    /// filled at episode start (`prepareNativeEpisode`).
    ///
    /// Differences from the tier-0 original, by design:
    /// - Resolves only the plan's ACTIVE seeds (§A.1b): a seed the carried-heap
    ///   rewrite made redundant is skipped entirely — its slab slot stays
    ///   unwritten and its validation cannot spuriously decline the entry.
    /// - Returns the four-state decline grammar instead of (null, *bool):
    ///   `SEED_CAPACITY_DECLINE` if the seed slots don't fit (before ANY slab
    ///   write), `SEED_MISMATCH_DECLINE` if an `upvalue_cell` /
    ///   `upvalue_slot_alias` / snapshot-open-cell / disjointness check failed
    ///   (mid-loop; earlier seeds' dead-scratch slots may already be written,
    ///   which is harmless since the decline means nothing runs this candidate),
    ///   `SEED_HASH_DECLINE` if a `hash_cell` seed failed validation (the
    ///   0-bits slot is still written, exactly like the original, so tier-1a
    ///   sees the same slab state), else `SEED_OK`.
    /// - Allocation-free and GC-safe: resolution + validation only (upvalue
    ///   reads, global lookups, hash-chain walks). Deliberately NOT a
    ///   `nativegen.BodyCallout` row — that enum answers "can a heap φ die
    ///   across this MID-ITERATION call site", and this runs once at entry
    ///   before any φ is live. See the `BodyCallout` header.
    fn nativeSeedFn(
        ctx: *const trace.NativeSeedCtx,
        ct: *const trace.TraceCode,
        plan_bits: u64,
    ) callconv(.c) u64 {
        // The plan arrives by value (see `NativeSeedCtx.seed_fn`): reconstruct the
        // bitmap wrapper locally.
        const plan = nativegen.SeedPlan{ .bits = plan_bits };
        const self: *Vm = @ptrCast(@alignCast(ctx.vm));
        self.trace.seed_callouts +|= 1;
        const closure: *const function.Closure = @ptrCast(@alignCast(ctx.closure));
        const proto: *const Proto = @ptrCast(@alignCast(ctx.proto.?));
        // Doc 87 Phase 2: a Shape A glue trace addresses all slots (including
        // synthetic seeds) relative to the caller frame's base.
        const seed_base: usize = if (ct.glue) |*gm| blk: {
            if (self.depth < @as(usize, gm.pop_count) + 1) return trace.NativeSeedCtx.SEED_CAPACITY_DECLINE;
            break :blk self.frames[self.depth - 1 - gm.pop_count].base;
        } else ctx.base;
        // Capacity over ACTIVE seeds only — an inactive seed's slot is never
        // written, so it cannot demand slab room.
        var count: usize = if (ct.glue) |*gm|
            gm.entrySlotBound(proto.num_registers)
        else
            ct.entryWindow();
        {
            var m = plan.bits;
            while (m != 0) : (m &= m - 1) {
                const i: usize = @ctz(m);
                count = @max(count, @as(usize, ct.inputs[i].slot) + 1);
            }
        }
        if (seed_base + count > ctx.reg_capacity) return trace.NativeSeedCtx.SEED_CAPACITY_DECLINE;
        var ok = true;
        var active_bits = plan.bits;
        while (active_bits != 0) : (active_bits &= active_bits - 1) {
            const i: usize = @ctz(active_bits);
            const seed = ct.inputs[i];
            // Doc 43 P5: upvalue_cell resolution/verification failure declines
            // the whole candidate (the capacity grammar — the emitted prologue
            // routes it to the capacity exit → `.next_candidate`); tier-1a
            // must not run either (`uref` has nothing to re-derive from).
            if (seed.kind == .upvalue_cell) {
                const bits = self.resolveUpvalueCellBits(seed_base, closure, seed) orelse
                    return trace.NativeSeedCtx.SEED_MISMATCH_DECLINE;
                if (seed.verify) {
                    if (self.regGet(seed_base + seed.slot).payload.bits != bits)
                        return trace.NativeSeedCtx.SEED_MISMATCH_DECLINE;
                } else {
                    self.regSet(seed_base + seed.slot, Value{ .tag = .int, .payload = .{ .bits = bits } });
                }
                continue;
            }
            // Doc 53: same validation + decline grammar as `seedTraceInputs`'s
            // arm — whole-candidate decline, nothing to re-derive from.
            if (seed.kind == .upvalue_slot_alias) {
                if (!self.upvalueSlotAliasOk(seed_base, seed))
                    return trace.NativeSeedCtx.SEED_MISMATCH_DECLINE;
                continue;
            }
            // The page copied it from the run's result (`emitEntryClosures`).
            if (seed.kind == .entry_closure) continue;
            const v = switch (seed.kind) {
                .upvalue_cell, .upvalue_slot_alias, .entry_closure => unreachable, // handled above
                .upvalue => blk: {
                    const cell = closure.upvalues[seed.source];
                    if (ct.glue != null) {
                        if (self.cellOpenAtOrAbove(cell, seed_base))
                            return trace.NativeSeedCtx.SEED_MISMATCH_DECLINE;
                    } else if (std.debug.runtime_safety) {
                        std.debug.assert(!self.cellOpenAtOrAbove(cell, seed_base));
                    }
                    break :blk cell.get();
                },
                .caller_upvalue => blk: {
                    if (self.depth <= seed.caller_depth) break :blk Value.nil();
                    const cell = self.frames[self.depth - 1 - seed.caller_depth].closure.upvalues[seed.source];
                    if (self.cellOpenAtOrAbove(cell, seed_base))
                        return trace.NativeSeedCtx.SEED_MISMATCH_DECLINE;
                    break :blk cell.get();
                },
                .lib_native => if (seed.source < self.lib_natives.len) (if (self.lib_natives[seed.source]) |n| Value.heap(&n.header) else Value.nil()) else Value.nil(),
                .string_metatable => if (self.string_metatable) |smt| Value.heap(&smt.header) else Value.nil(),
                .global => self.seedGlobal(proto.constants[seed.source]),
                .hash_cell => blk: {
                    const cell_bits = seedHashCell(self.regGet(seed_base + seed.table_reg), ct.consts[seed.source], seed.expected_count);
                    if (cell_bits == 0) ok = false;
                    break :blk Value{ .tag = .int, .payload = .{ .bits = cell_bits } };
                },
                // Doc 36: same as seedTraceInputs's callee_upvalue arm.
                // Defensive: seed nil if the callee changed; guard_func deopts.
                .callee_upvalue => blk: {
                    const callee_val = self.regGet(seed_base + seed.callee_slot);
                    if (!callee_val.isHeap() or callee_val.heapType() != .function) break :blk Value.nil();
                    const callee_cl = function.Closure.fromHeader(callee_val.asHeap());
                    if (seed.source >= callee_cl.upvalues.len) break :blk Value.nil();
                    const cell = callee_cl.upvalues[seed.source];
                    if (self.cellOpenAtOrAbove(cell, seed_base))
                        return trace.NativeSeedCtx.SEED_MISMATCH_DECLINE;
                    break :blk cell.get();
                },
                // Doc 43 P4: same as seedTraceInputs's callee_global arm — the
                // name lives in the trace const pool, resolution is proto-free.
                .callee_global => self.seedGlobal(ct.consts[seed.source]),
                // Doc 81 §7: same as seedTraceInputs's globals arm.
                .globals => Value.heap(&self.globals.header),
            };
            self.regSet(seed_base + seed.slot, v);
        }
        // Every upvalue seed is active (`computeSeedPlan`), so the proof sees
        // the same seeds as `seedTraceInputs`'s.
        if (ct.upvalue_disjoint_check and !self.upvalueClassesDisjoint(seed_base, closure, ct))
            return trace.NativeSeedCtx.SEED_MISMATCH_DECLINE;
        return if (ok) trace.NativeSeedCtx.SEED_OK else trace.NativeSeedCtx.SEED_HASH_DECLINE;
    }

    /// A global seed's value, out of line so the probe stays out of the
    /// per-entry seed loops (`seedTraceInputs`, `nativeSeedFn`), which most
    /// traces run without a global seed.
    noinline fn seedGlobal(self: *Vm, name: Value) Value {
        return self.globals.getHeap(name);
    }

    /// A `hash_cell` seed's value-cell pointer, or 0 when `vtab` is not a
    /// table holding `key` at population `expected_count` (a real cell
    /// pointer is never null). Out of line, as `seedGlobal`. A metatable
    /// does not decline the seed: the trace's `guard_table` on this table
    /// checks it, with the aux the recorder chose (`trace_finalize` asserts
    /// that one precedes every `href`, doc 77 §4.1).
    noinline fn seedHashCell(vtab: Value, key: Value, expected_count: u32) u64 {
        if (!(vtab.isHeap() and vtab.heapType() == .table)) return 0;
        const tbl = table.Table.fromHeader(vtab.asHeap());
        const cell = tbl.fieldPtr(key) orelse return 0;
        if (tbl.hash.count() != expected_count) return 0;
        return @intFromPtr(cell);
    }

    /// Doc 22 §B.3: the tier-1a seeding twin, installed into
    /// `NativeSeedCtx.seed_tier1a_fn` at VM init and called from `driveChain`'s
    /// chain seams (trace.zig `seedForTier1a`) before each `irinterp.execute`
    /// of a seeded successor. Unlike the C-ABI plan twin (`nativeSeedFn`) it
    /// resolves the FULL input set — tier-1a's `slot_load`s read every
    /// synthetic slot; a seed plan is a native-page concept (carried-heap
    /// rewrites) that never deactivates tier-1a's needs — so it delegates to
    /// `seedTraceInputs` itself, guaranteeing byte-identical resolution +
    /// validation to a dispatcher entry, and maps the (window, native_eligible)
    /// result onto the ctx tri-state:
    /// - null window → SEED_CAPACITY_DECLINE (nothing written),
    /// - hash-cell validation failure → SEED_HASH_DECLINE (the 0-bits slot IS
    ///   written, exactly like the dispatcher — tier-1a's `href` re-derives the
    ///   cell and side-exits at the same guard, so it remains runnable),
    /// - else SEED_OK.
    /// The returned (widened) window is discarded: chain seams execute with the
    /// caller's window, whose lane pointers view the same slab — the synthetic
    /// slots sit in dead scratch above the frame that the capacity check just
    /// bounded, and `RegWindow` accessors are unbounded pointer offsets.
    fn nativeSeedTier1aFn(ctx: *const trace.NativeSeedCtx, ct: *const trace.TraceCode) u64 {
        const self: *Vm = @ptrCast(@alignCast(ctx.vm));
        const closure: *const function.Closure = @ptrCast(@alignCast(ctx.closure));
        const proto: *const Proto = @ptrCast(@alignCast(ctx.proto.?));
        const seed_base: usize = if (ct.glue) |*gm| blk: {
            if (self.depth < @as(usize, gm.pop_count) + 1) return trace.NativeSeedCtx.SEED_CAPACITY_DECLINE;
            break :blk self.frames[self.depth - 1 - gm.pop_count].base;
        } else ctx.base;
        var native_eligible = true;
        return switch (self.seedTraceInputs(ct, seed_base, closure, proto, RegWindow.empty, &native_eligible)) {
            .ok => if (native_eligible)
                trace.NativeSeedCtx.SEED_OK
            else
                trace.NativeSeedCtx.SEED_HASH_DECLINE,
            .decline => |why| switch (why) {
                .capacity => trace.NativeSeedCtx.SEED_CAPACITY_DECLINE,
                .mismatch => trace.NativeSeedCtx.SEED_MISMATCH_DECLINE,
                .unusable => unreachable,
            },
        };
    }

    // (Doc 44 D11's `nativeSelfCallPush` C-ABI push helper lived here until
    // doc 54 P2 rebuilt its last caller — the continuation-page push
    // epilogue — on the inline emitted sequence (`emitInlineSelfPush`) and
    // deleted it. Every check it re-derived per push is now an emit-time
    // static, the per-episode `descent_ok` byte, or an inline wall; its
    // VM-state effect survives byte-for-byte in the emitted sequence, and
    // its structural premises keep jit-debug asserts in
    // `nativeFrameMotionAssert` below.)

    /// Doc 54 P1: the jit-debug-only structural-invariant assert for inline
    /// native frame motion, installed into
    /// `NativeSeedCtx.frame_motion_assert_fn` ONLY in `-Djit-debug` builds
    /// and called by the emitted pop sequence after its net-pushed floor.
    /// This is where every frame-identity check the old `nativeSelfRetPop`
    /// helper re-derived per pop keeps a debug assert that can bite (the
    /// doc's sabotage protocol): the checks were dropped from the hot path
    /// because their premises are episode-LOCAL — nothing but this episode's
    /// own emitted code mutates `frames[]`/`depth` mid-episode (tier-0
    /// dispatch, host reentry, and error unwind are all episode
    /// terminators), so with net > 0 the top frame is one THIS episode
    /// pushed (step 6 of the inline push), and its identity/adjacency hold
    /// by construction. The final two asserts pin the descent gate's
    /// region premise: no activation is open for the whole episode, so
    /// `dropRegionActivation` can close nothing and reduces to the emitted
    /// context-clear replica.
    fn nativeFrameMotionAssert(ctx: *const trace.NativeSeedCtx, nreg: u64) callconv(.c) void {
        const self: *Vm = @ptrCast(@alignCast(ctx.vm));
        std.debug.assert(self.depth >= 2);
        const frame = &self.frames[self.depth - 1];
        const parent = &self.frames[self.depth - 2];
        std.debug.assert(frame.base == ctx.base);
        std.debug.assert(frame.call_seq == ctx.call_seq);
        const proto: *const Proto = @ptrCast(@alignCast(ctx.proto.?));
        std.debug.assert(frame.closure.proto == proto);
        std.debug.assert(parent.closure.proto == proto);
        std.debug.assert(frame.base == parent.base + nreg);
        std.debug.assert(!self.reg_top_pending);
        std.debug.assert(self.final_cut == null);
        std.debug.assert(self.trace.region_policy.noOpenActivation());
        std.debug.assert(self.trace.region_policy.activeRegionFor(frame.call_seq) == null);
    }

    /// Doc 22 §B.1: publish the current activation into the per-VM seeding ctx
    /// at native-episode start, so a seeded page's baked `&ctx` (B-ii) and
    /// `driveChain`'s tier-1a seeding (B-iii) describe THIS entry. `proto` +
    /// `call_seq` are the freshness stamp consumers check (`stubEnterable`,
    /// B-iv). No-op when the ctx is absent (hand-built test TraceStates).
    /// Pub for the doc 54 P0 gate-publication test only — production callers
    /// are all inside this file.
    pub fn prepareNativeEpisode(self: *Vm, closure: *const function.Closure, proto: *const Proto, base: usize) void {
        // Doc 89 §6.12: tier 1a's frame room for this activation.
        self.trace.exec_room = self.roomAt(base);
        const ctx = self.trace.registry.native_seed_ctx orelse return;
        ctx.vm = self;
        ctx.closure = closure;
        ctx.base = base;
        ctx.reg_capacity = stack_slots;
        ctx.proto = proto;
        ctx.call_seq = self.frames[self.depth - 1].call_seq;
        ctx.globals = self.trace.rec_globals_header;
        ctx.string_metatable = if (self.string_metatable) |smt| &smt.header else null;
        ctx.lib_natives_ptr = @ptrCast(&self.lib_natives);
        ctx.lib_natives_len = self.lib_natives.len;
        // Doc 54 P2: new episode → all row-free hit-counter records go cold
        // (their `gen` no longer matches) and the touched drain list starts
        // empty. This funnel is the episode-entry init point: every
        // frame-motion-capable entry passes through here (the quiet and full
        // head paths both prepare before running), and unprepared episodes
        // (pure loop chains) have no frame-motion slots to publish with.
        // Since doc 54 P2 deleted the push helper, nothing calls this
        // mid-episode — the inline push refreshes closure/base/call_seq
        // directly in emitted code and deliberately leaves gen/touched alone.
        //
        // Rollover discipline (amendment, codex round-2 blocker): the gen
        // SATURATES at maxInt — skipping 0 would be insufficient because
        // every nonzero generation is eventually reused, and an ancient
        // record stamped `gen = k` would falsely match a reused
        // `episode_gen = k`, silently skipping the counter reset/touched
        // publication. Advance FIRST, then compute `descent_ok` from the
        // resulting generation (codex round-3 pin), so the saturated state
        // is self-consistent: at maxInt the descent gate is dead, no
        // frame-motion sequence commits, `frame_motion_taken` never sets,
        // and therefore no rowless follow or counter publication can occur
        // ever again — permanent fail-closed disable at zero emitted-code
        // cost. Gen 0 stays the permanent cold sentinel (records start
        // there; the first prepared episode is gen 1).
        if (ctx.episode_gen != std.math.maxInt(u64)) ctx.episode_gen += 1;
        ctx.touched_len = 0;
        // Doc 54 P0 (+P2 amendment conjunct): the episode descent gate —
        // all conjuncts are episode-invariant (see
        // `NativeSeedCtx.descent_ok`), so the byte published here holds for
        // every inline push in the episode.
        //
        // The region conjunct is "no activation is open", not "no region is
        // admitted" (`receiptsInert`, which it was until 2026-11-11): the
        // second stays false for the rest of the program once one loop nest
        // has linked, and recursion then paid a dispatcher entry per call
        // (fib(30) after a 300x300 nest: 10,092 M instructions against
        // 1,016 M). What frame motion needs is that a pop closes no
        // activation and that the receipts a row-free episode skips are
        // no-ops; both follow from an empty `region_profit` for the one-shot
        // pages frame motion is confined to (`RegionPolicy.noOpenActivation`,
        // `receiptInertFor`).
        self.syncRegionCallerContext();
        const base_motion_ok = self.trace.region_policy.noOpenActivation() and
            !self.reg_top_pending and self.final_cut == null;
        ctx.descent_ok = @intFromBool(base_motion_ok and ctx.episode_gen != std.math.maxInt(u64));
        ctx.glue_ok = if (!self.reg_top_pending and self.final_cut == null and
            !self.trace.config.record_exec_log and self.depth >= 2)
            self.trace.region_policy.glueMotionPerm(self.depth, self.frames[self.depth - 2].call_seq)
        else
            0;
        ctx.unicode_pinned = @intFromBool(self.unicode_version_pinned);
    }

    inline fn syncRegionCallerContext(self: *Vm) void {
        if (self.depth >= 2) {
            self.trace.region_policy.setCallerContext(self.depth - 1, self.frames[self.depth - 2].call_seq);
        } else {
            self.trace.region_policy.clearCallerContext();
        }
    }

    // ---- native / callValue boundary scratch --------------------------------
    // The native ABI (`NativeFn`/`NativeMultiFn`/`callValue`) speaks contiguous
    // `[]Value` slices, which the SoA register file cannot view directly. These
    // materialize the slice into `boundary_scratch` (absolute-indexed like the
    // register file) — gather operands in before the call, scatter results back
    // after. Cold (a native call is a trace barrier), so the per-element copy is
    // off the path SoA exists to speed up.

    /// Gather registers `[lo, hi)` into `boundary_scratch` and return that slice
    /// as a contiguous `[]Value` (read-only operand view for a native).
    inline fn gatherScratch(self: *Vm, lo: usize, hi: usize) []Value {
        // The lanes and the scratch are read into locals once: the stores
        // below may alias `self` as far as the compiler knows, which made it
        // reload all three pointers on every element.
        const tags = self.tags.ptr;
        const payloads = self.payloads.ptr;
        const scratch = self.boundary_scratch.ptr;
        var i = lo;
        while (i < hi) : (i += 1) scratch[i] = .{ .tag = @fromBackingInt(@intCast(tags[i])), .payload = .{ .bits = payloads[i] } };
        return self.boundary_scratch[lo..hi];
    }

    /// A writable `boundary_scratch` slice `[lo, hi)` for a native's result `out`
    /// (write-only; the contents are undefined until the native fills them).
    inline fn scratchOut(self: *Vm, lo: usize, hi: usize) []Value {
        return self.boundary_scratch[lo..hi];
    }

    /// Scatter `boundary_scratch[lo, hi)` back into the register file after a
    /// native wrote its results there.
    inline fn scatterScratch(self: *Vm, lo: usize, hi: usize) void {
        // Pointers in locals, as in `gatherScratch`.
        const tags = self.tags.ptr;
        const payloads = self.payloads.ptr;
        const scratch = self.boundary_scratch.ptr;
        var i = lo;
        while (i < hi) : (i += 1) {
            tags[i] = @backingInt(scratch[i].tag);
            payloads[i] = scratch[i].payload.bits;
        }
    }

    /// Install the built-in globals (the host-effect boundary) from the single
    /// `base_natives` registry — the same table the keyframe restorer reads to
    /// rebind a serialized native by name, so install and restore can never drift.
    fn installBaseLib(self: *Vm) Error!void {
        // A system group's natives wait for `enableSystem` (doc 65 Q5).
        for (base_natives, &base_templates) |bn, *template| {
            if (bn.groups == system.Groups.none) try self.defineNative(bn, template);
        }
        for (base_constants) |c| try self.defineConstant(c);
        try stdjson.install(self);
        // `arg` is a real (initially empty) table so the lint, tests, the wasm
        // host, and keyframe restore all see a table; `arg[i]` is nil until the
        // CLI host fills it from process args (`main.zig`, at the host boundary).
        const arg_table = try self.heap.newTable();
        try self.globals.set(self.gpa, try self.heap.internValue("arg"), Value.heap(&arg_table.header));
        // `_VERSION` — a bare global string (Lua seeds its own value here). A
        // normal interned heap string in `globals`, so it serializes/restores
        // through the keyframe path with no special-casing.
        try self.globals.set(self.gpa, try self.heap.internValue("_VERSION"), try self.heap.internValue(mahina_version));
        // `_G` — the global environment exposed as a global referencing *itself*
        // (Lua's reflective handle: `_G[name]`, `_G.x = v`, `pairs(_G)`). The
        // globals table is an ordinary heap table (id 0), so this is just one more
        // entry whose value is a `HeapRef` back to that same table. The
        // self-referential edge serializes as `HeapRef{id=0}` and round-trips
        // through the two-pass keyframe restore like any other table edge (capture
        // stores ids, never recurses into the referent — no cycle hazard).
        try self.globals.set(self.gpa, try self.heap.internValue("_G"), Value.heap(&self.globals.header));
        // The module system's runtime tables (`package.loaded`/`preload`/`path`/
        // `searchers`/…). Runs after the `defineNative` loop, which has created the
        // `package` table (via the `searchpath` registry entry) and the `require`
        // global. Pure heap tables/strings/natives off `globals` → captured/restored
        // by the keyframe path; the searcher natives rebind by name (manual entries).
        try stdpackage.installPackageRuntime(self);
    }

    /// Give the VM its clock. `os.clock` and `os.nsclock` count from a zero
    /// placed `clock_last_ns` before the reading taken here: the moment of
    /// the call for a VM that has not read the clock, and for a restored one
    /// the point where the program's last reading left off. So install it
    /// when the VM starts, or after a restore.
    pub fn setClockSource(self: *Vm, source: ClockSource) void {
        self.clock = .{ .source = source, .epoch_ns = source.nowNs(source.ctx) -% self.clock_last_ns };
    }

    /// Install the natives of `groups` (doc 65 §5.2): the host's switch for
    /// system access. Idempotent per group; a group is never uninstalled. The
    /// host sets `system` (and the clock and seed sources) itself — a replay VM
    /// enables the recording's groups with no host behind them.
    pub fn enableSystem(self: *Vm, groups: system.Groups) Error!void {
        for (base_natives, &base_templates) |bn, *template| {
            if (bn.groups == system.Groups.none or bn.aio) continue;
            // Installed by this call when one of its groups is new and none
            // was on before.
            if (bn.groups.overlaps(groups) and !bn.groups.overlaps(self.system_groups)) try self.defineNative(bn, template);
        }
        // `io.stdin`, and stdin as the default input (doc 65 §5.2).
        if (groups.stdio and !self.system_groups.stdio) {
            self.io_input = try self.newStdStream(system.stdin_id, .stdin, .read, "stdin");
        }
        self.system_groups = self.system_groups.unite(groups);
        try stdpackage.syncLoaded(self);
    }

    /// Doc 73 §7.6: install `aio`, run by `host`, for the groups already
    /// enabled (`aio.sleep` needs `clock`, the file operations `files`).
    /// A replay passes null: it takes every completion from the log. Call
    /// once, after `enableSystem`.
    pub fn enableAio(self: *Vm, host: ?system.AsyncHost) Error!void {
        self.aio = host;
        self.aio_enabled = true;
        for (base_natives, &base_templates) |bn, *template| {
            if (bn.aio and bn.groups.overlaps(self.system_groups)) try self.defineNative(bn, template);
        }
        try stdpackage.syncLoaded(self);
    }

    /// Reopen the files a keyframe restore left detached (doc 65 §4.1, Q7),
    /// for a VM that resumes live straight after the session it was captured
    /// from — a restart after a crash. Each file is reopened by path only if
    /// the host still sees it as the keyframe recorded it (size and
    /// modification time), and at the recorded position. A file that cannot
    /// be — changed since, gone, a temporary file, captured in a replay and so
    /// with no fingerprint — stays detached, and every operation on it raises.
    /// Opt-in: without this call, every restored handle refuses. Returns how
    /// many stayed detached. Call after setting `system`; a replay needs none
    /// of it (it never asks the host).
    pub fn reopenFiles(self: *Vm) usize {
        var detached: usize = 0;
        var it = self.heap.objects;
        while (it) |h| : (it = h.next) {
            if (h.type != .file) continue;
            const f = File.fromHeader(h);
            if (!f.detached) continue;
            if (self.reopenFile(f)) f.detached = false else detached += 1;
        }
        return detached;
    }

    fn reopenFile(self: *Vm, f: *File) bool {
        if (f.kind != .file) return false;
        const fp = f.fingerprint orelse return false;
        const sys = self.system orelse return false;
        const reopen = sys.vtable.reopen orelse return false;
        return reopen(sys.ctx, f.id, f.path, f.mode, fp) == null;
    }

    fn defineNative(self: *Vm, bn: BaseNative, template: *const function.Native) Error!void {
        // `manual` natives have no install slot — they exist in `base_natives` only
        // so the keyframe restorer can rebind them by name (e.g. the default
        // `package.searchers`, which `installPackageRuntime` places into an array).
        // One with a `slot` is created here, into its slot only.
        if (bn.manual and bn.slot == null) return;
        // Library initializers fill any bound cells before the VM can run.
        const native = if (bn.bound == 0)
            try self.heap.newNativeFrom(template)
        else
            try self.heap.newBoundNative(template, bn.bound);
        if (bn.slot) |s| {
            const cell = &self.lib_natives[@backingInt(s)];
            std.debug.assert(cell.* == null);
            cell.* = native;
        }
        if (bn.manual) return;
        if (bn.module) |mod| {
            const tbl = try self.getOrCreateModuleTable(mod);
            const fkey = try self.heap.internValue(bn.field.?);
            try tbl.set(self.gpa, fkey, Value.heap(&native.header));
        } else {
            const key = try self.heap.internValue(bn.name);
            try self.globals.set(self.gpa, key, Value.heap(&native.header));
        }
    }

    /// Fill the global `arg` table from host program arguments: `arg[0]` is the
    /// script path (`argv[0]`), `arg[i]` the i-th argument — the Lua convention.
    /// This is a **load-time host input**, set once at the host boundary
    /// (`main.zig`), so the interpreter exec core never reads argv mid-run and
    /// stays deterministic. The table is a normal heap table → serializes through
    /// the keyframe path. It is the only way a program sees its arguments
    /// (doc 65 Q3).
    pub fn populateArgs(self: *Vm, argv: []const []const u8) Error!void {
        const v = self.globals.get(try self.heap.internValue("arg"));
        if (!(v.isHeap() and v.heapType() == .table)) return; // installBaseLib guarantees a table
        const tbl = table.Table.fromHeader(v.asHeap());
        // S-B: command-line arguments are host text and must be valid UTF-8 before
        // they enter the string heap, so the `arg[]` table (and its keyframe) holds
        // only valid UTF-8. Validate *all* args first so a malformed later arg leaves
        // the table untouched rather than half-filled — population is atomic.
        // Load-time (no Lua frame) → level 0, message verbatim.
        for (argv) |a| {
            if (!std.unicode.utf8ValidateSlice(a))
                return self.raiseLocatedError("command-line argument is not valid UTF-8", 0);
        }
        for (argv, 0..) |a, idx| {
            try tbl.set(self.gpa, Value.int(@intCast(idx)), try self.heap.internValue(a));
        }
    }

    /// Install a module constant (e.g. `math.pi`) as a field of its module table.
    /// The value is a non-heap `Value` literal from the registry, so there is no
    /// allocation beyond the (interned) key and the on-demand module table.
    fn defineConstant(self: *Vm, c: ModuleConst) Error!void {
        const tbl = try self.getOrCreateModuleTable(c.module);
        const fkey = try self.heap.internValue(c.field);
        try tbl.set(self.gpa, fkey, c.value);
    }

    /// Fetch the global module table `name`, creating and binding it on first use.
    /// Module tables are ordinary heap tables reachable from `globals`, so they
    /// capture/restore through the keyframe path with no special-casing.
    /// `pub` so `stdlib/package.zig`'s `installPackageRuntime` can populate the
    /// `package` table after the registry install loop.
    pub fn getOrCreateModuleTable(self: *Vm, name: []const u8) Error!*table.Table {
        if (std.mem.eql(u8, name, stdio.methods_module)) {
            if (self.file_methods == null) self.file_methods = try self.heap.newTable();
            return self.file_methods.?;
        }
        const key = try self.heap.internValue(name);
        const existing = self.globals.get(key);
        if (existing.isHeap() and existing.heapType() == .table) {
            return table.Table.fromHeader(existing.asHeap());
        }
        const tbl = try self.heap.newTable();
        try self.globals.set(self.gpa, key, Value.heap(&tbl.header));
        return tbl;
    }

    /// Execute a top-level chunk and return its first returned value (`nil` if it
    /// returns nothing or falls off the end via `halt`).
    /// Seed `next_proto_id` from the static chunk's proto tree so runtime-`load`ed
    /// protos receive globally-unique ids. Ids are assigned pre-order from 0, so
    /// the count of protos equals (max id + 1). Idempotent-ish: takes the max of
    /// the current counter and the tree's count, so calling it on the main chunk
    /// after loads have already bumped the counter never lowers it.
    pub fn seedProtoIds(self: *Vm, proto: *const Proto) void {
        const count = countProtos(proto);
        if (count > self.next_proto_id) self.next_proto_id = count;
    }

    fn countProtos(proto: *const Proto) u32 {
        var n: u32 = 1;
        for (proto.protos) |child| n += countProtos(child);
        return n;
    }

    /// 2c-F (doc 17): a fresh top-level execution epoch must not inherit armed
    /// native links from a prior completed run on this VM. An armed exit slot left
    /// over from a previous epoch could still point at a live, in-cache child body
    /// and fire a native→native handoff on this run's first hot entry — bypassing
    /// the dispatcher's safepoint/GC boundary with fresh-run register/stack state
    /// the handoff never established. That is the layout-dependent rerun hazard the
    /// codex `gpt-5.6-sol` review flagged as a blocker: the exit-slot hardening
    /// (`armNativeLink` derive-not-trust + `compileImpl` in-page validation) proves
    /// address provenance but NOT dynamic-entry validity across an epoch, so a
    /// stale-but-in-bounds link can still fire. Reset every armed slot to
    /// `shared_exit` here; links re-arm from observations made during THIS run.
    /// Applies ONLY to the fresh `run`/`start` entry — NOT `exec()` resume after a
    /// `.suspended` (a continuation of the SAME epoch, where the dispatcher's
    /// observation-window disarm, 2.3c-0e, governs) and not nested function calls.
    /// Begin a fresh top-level tiering epoch (every `run`/`start`). Fail-closed on a
    /// dirty entry (`depth != 0`) BEFORE mutating any epoch state — see
    /// `Error.DirtyTopLevelEntry`. A genuine fresh entry always has `depth == 0`
    /// (init 0; a successful top-level return decrements back to 0; suspend/error
    /// deliberately leave frames live, and those resume via `exec()`, never here).
    /// When the region-accounting map lands (doc 17, H-3 / Increment 3) its
    /// `clearRetainingCapacity()` goes here too, after this same guard.
    fn beginTopLevelEpoch(self: *Vm) Error!void {
        if (self.depth != 0) return error.DirtyTopLevelEntry;
        self.clearUncaughtFault();
        self.retireFinalCut(); // doc 21: the previous run's cut is stale now
        self.trace.disarmAllLinks();
        // Retire the whole trace cache at the epoch boundary (doc 17 H-2 part 3): a
        // trace's proto-literal string konsts must not root interned strings across a
        // top-level run, or a record mode carries a static literal alive into the next
        // epoch while `.off` sweeps it, diverging the re-interned id. Runs AFTER
        // `disarmAllLinks` (which empties `armed_links`) so no inbound native link
        // touches a freed trace. A no-op for the common single-`run` case (empty cache).
        self.trace.clearCache();
        if (self.effect_mode == .replay) {
            if (self.pkg_map_set) {
                if (!pkg_map.eql(self.pkg_map, self.effect_log.pkg_map)) {
                    return error.PackageMapMismatch;
                }
            } else if (!self.effect_log.pkg_map.isEmpty()) {
                try self.adoptValidatedPackageMap(self.effect_log.pkg_map);
            }
        }
        self.pkg_map_locked = true;
    }

    pub fn run(self: *Vm, proto: *const Proto) Error!Value {
        return self.runLine(proto, &.{}, null);
    }

    /// `run` for one line of a REPL session (doc 75 §6): the root closure's
    /// upvalues are the cells of the session's locals. `carried` fills the
    /// first of them; the rest are fresh cells holding nil, which the line's own
    /// top-level `local`s assign. `line` receives the root closure as soon as it
    /// exists (even when the run then fails), and the closure is kept as a GC
    /// root for the VM's life, since the session holds its cells.
    pub fn runLine(self: *Vm, proto: *const Proto, carried: []const *function.Upvalue, line: ?*?*function.Closure) Error!Value {
        // JIT coverage time attribution (gated): bracket the whole run for the
        // denominator (`run_cycles`) and seed `last_event_tsc` so the first tier-0
        // span isn't a bogus delta-from-zero. Host TSC only (0 on wasm). See
        // `trace.readCycles` for the determinism argument (diagnostic, report-only).
        const cov_run_start = if (self.trace.config.coverage) trace.readCycles() else 0;
        if (self.trace.config.coverage) self.trace.last_event_tsc = cov_run_start;
        defer if (self.trace.config.coverage) {
            self.trace.run_cycles +|= trace.cycleDelta(trace.readCycles(), cov_run_start);
        };
        try self.beginTopLevelEpoch();
        self.seedProtoIds(proto);
        if (proto.num_registers > self.regCapacity()) return Error.StackOverflow;
        self.fillNil(0, proto.num_registers);
        // The main chunk runs as a closure with no upvalues. It is GC-linked and
        // freed at `deinit`; its `proto` pointer is only dereferenced during this
        // call, so a stack-local test `Proto` is fine.
        const top = try self.heap.newClosure(proto, proto.upvalues.len);
        for (top.upvalues, 0..) |*cell, i| {
            cell.* = if (i < carried.len) carried[i] else try self.heap.newClosedUpvalue(Value.nil());
        }
        if (line) |out| {
            out.* = top;
            try self.host_refs.append(self.gpa, .{ .value = Value.heap(&top.header), .generation = 0 });
        }
        try self.pushFrame(top, 0, 0, 0);
        // `run` never arms `suspend_ctl`, so `exec` always finishes here.
        const outcome = self.exec() catch |err| {
            // Doc 65 §7: `os.exit` ends the run, not the VM. Unwind every
            // frame, as a finished run leaves the stack, so the host can
            // still snapshot and reuse the VM. A debugger's terminate
            // (doc 86 §5.5) ends a run the same way.
            if (err == Error.Exit or err == Error.DebugTerminated) self.abandonRun();
            return err;
        };
        switch (outcome) {
            .finished => |fr| return if (fr.count >= 1) self.regGet(fr.reg) else Value.nil(),
            .suspended => unreachable,
        }
    }

    /// Like `run`, but returns the raw `ExecOutcome` so a caller that armed
    /// `suspend_ctl` can observe a mid-execution `.suspended`. Sets up the main
    /// chunk's frame exactly as `run` does. Resume after a `.suspended` by
    /// calling `exec()` again (the cursor is parked in `frames[depth-1]`).
    pub fn start(self: *Vm, proto: *const Proto) Error!ExecOutcome {
        try self.beginTopLevelEpoch();
        self.seedProtoIds(proto);
        if (proto.num_registers > self.regCapacity()) return Error.StackOverflow;
        self.fillNil(0, proto.num_registers);
        const top = try self.heap.newClosure(proto, 0);
        try self.pushFrame(top, 0, 0, 0);
        return self.exec();
    }

    /// Locate the call site `level` frames up from the top of the live stack.
    /// `level == 1` is the topmost frame — its live pc is the in-flight call/fault
    /// (a native runs inline, so when it faults the topmost frame is its caller and
    /// that pc is the `.call`). Deeper levels are *parent* frames whose pc is the
    /// resume cursor (one past their outgoing call), so the call-site instruction is
    /// `pc -| 1`, unless the parent is in flight (doc 61 §4.2: it re-entered from
    /// inside its own instruction, which `pc` names) — the same leaf-vs-parent rule
    /// as `backtraceFrames`. Returns
    /// `null` for `level == 0`, `level > depth` (past the stack — Lua suppresses
    /// the location prefix in that case), or an empty stack.
    pub fn callSiteAt(self: *Vm, level: usize) ?CallSite {
        if (self.depth == 0 or level == 0) return null;
        // Lua counts C functions as levels, with no location. Four live here:
        // the native that called the running native (`callValue`), the
        // `pcall`/`xpcall` beneath each protected frame (doc 68 §5), a
        // native-body coroutine's frame (doc 73), and a resumable native's
        // activation (doc 68 §5.1).
        var lvl = level;
        if (self.unparkedNative() != null) {
            if (lvl == 1) return null;
            lvl -= 1;
        }
        var idx = self.depth;
        while (idx > 0) {
            idx -= 1;
            // Doc 73: a native-body coroutine's frame is that native, the
            // coroutine's bottom: it and every level below it are unlocated.
            if (self.isNativeBodyFrame(idx)) return null;
            if (native_act.kindOf(self.frames[idx].closure.proto) != null) {
                // On top and out of flight, a step of it is running: it
                // is the running native, which is no level, as a native
                // an instruction calls is none. Otherwise it called the
                // running code, from C.
                if (idx == self.depth - 1 and !self.frames[idx].in_flight) continue;
                if (lvl == 1) return null;
                lvl -= 1;
                continue;
            }
            if (lvl == 1) return self.siteOf(idx);
            lvl -= 1;
            if (self.frames[idx].ctl.protect != .none) {
                if (lvl == 1) return null;
                lvl -= 1;
            }
        }
        return null;
    }

    /// The running native, when `callValue` called it and no frame has been
    /// pushed since (`unparked_native`).
    /// The native the running native was called as, Lua's `ci->func`: for
    /// one that reads its bound values. A native a native called
    /// (`callValue`) is the unparked one; one an instruction called is the
    /// callee of the top frame's call, which stays in its slot, in flight,
    /// while it runs.
    /// The library's own native `which` (`function.LibNative`), as a value.
    /// Every slot is filled with the base library, and the keyframe
    /// restorer refuses a real run's snapshot that lacks one; nil only in a
    /// hand-built VM, where calling it raises as any nil call does.
    pub fn libNative(self: *const Vm, comptime which: function.LibNative) Value {
        const n = self.lib_natives[@backingInt(which)] orelse return Value.nil();
        return Value.heap(&n.header);
    }

    pub fn calledNative(self: *const Vm) *function.Native {
        if (self.unparkedNative()) |nat| return @constCast(nat);
        const f = &self.frames[self.depth - 1];
        std.debug.assert(f.in_flight);
        const call = bytecode.callOperandsOf(f.closure.proto.code[f.pc]).?;
        return function.Native.fromHeader(self.regGet(f.base + call.a).asHeap());
    }

    fn unparkedNative(self: *const Vm) ?*const function.Native {
        return if (self.unparked_depth == self.depth) self.unparked_native else null;
    }

    fn siteOf(self: *Vm, idx: usize) CallSite {
        const f = &self.frames[idx];
        const proto = f.closure.proto;
        const is_top = idx == self.depth - 1;
        // Doc 61 §4.2: a parent in flight is inside its own instruction (a
        // metamethod's `.add`, a native's `.call`), not one past a call.
        const pc: usize = if (is_top or f.in_flight) f.pc else f.pc -| 1;
        // The compiler stamped the span with its line in the proto's own chunk,
        // so a runtime-`load`ed chunk reports its own lines.
        const span: bytecode.Span = if (pc < proto.spans.len) proto.spans[pc] else .{};
        return .{
            .proto = proto,
            .base = f.base,
            .pc = pc,
            .span = span,
            .line = span.line,
        };
    }

    /// The name of a native without a Lua call site. The public registration
    /// wins even if the guest moved or replaced that binding. A native with
    /// no public registration uses the shortest alias in the globals or in
    /// `package.loaded` modules, breaking ties by the rendered name's bytes.
    /// The diagnostic lookup only borrows names and leaves the VM untouched.
    fn loadedNativeName(self: *const Vm, nat: *const function.Native) NativeName {
        if (nat.host != null) {
            if (std.mem.indexOfScalar(u8, nat.name, '.')) |dot| return .{ .module = nat.name[0..dot], .field = nat.name[dot + 1 ..] };
            return .{ .field = nat.name };
        }
        // Manual rows and hidden modules (like @file) carry registry keys
        // for internal natives. Only public globals and modules name them here.
        for (base_natives) |bn| {
            if (bn.manual or !std.mem.eql(u8, bn.name, nat.name)) continue;
            const top = bn.module orelse bn.name;
            if (top.len != 0 and top[0] == '@') break;
            return .{ .module = bn.module orelse "", .field = if (bn.module != null) bn.field.? else bn.name };
        }

        const g = Value.heap(&self.globals.header);
        var best = fieldNameOf(g, nat, "", null);
        const loaded = self.fieldByName(self.fieldByName(g, "package"), "loaded");
        if (loaded.isHeap() and loaded.heapType() == .table) {
            var it = table.Table.fromHeader(loaded.asHeap()).hash.iterator();
            while (it.next()) |e| {
                const mod = e.value_ptr.*;
                if (mod.isHeap() and mod.asHeap() == g.asHeap()) continue;
                const module = strBytes(e.key) orelse continue;
                best = fieldNameOf(mod, nat, module, best);
            }
        }
        return best orelse .{ .field = "?" };
    }

    /// Fold a module's aliases into the best candidate found so far.
    fn fieldNameOf(t: Value, nat: *const function.Native, module: []const u8, previous: ?NativeName) ?NativeName {
        if (!(t.isHeap() and t.heapType() == .table)) return previous;
        var best = previous;
        var it = table.Table.fromHeader(t.asHeap()).hash.iterator();
        while (it.next()) |e| {
            const v = e.value_ptr.*;
            if (!(v.isHeap() and v.asHeap() == &nat.header)) continue;
            const candidate: NativeName = .{ .module = module, .field = strBytes(e.key) orelse continue };
            if (best == null or candidate.precedes(best.?)) best = candidate;
        }
        return best;
    }

    /// Raw `t[name]` for a string key, or nil when `t` is not a table or
    /// `name` was never interned (then no table can hold it).
    fn fieldByName(self: *const Vm, t: Value, name: []const u8) Value {
        if (!(t.isHeap() and t.heapType() == .table)) return Value.nil();
        const key = self.heap.internedLookup(name) orelse return Value.nil();
        return table.Table.fromHeader(t.asHeap()).get(Value.heap(&key.header));
    }

    /// The field part of a native's registered name for a located call site.
    fn nativeDisplayName(nat: *const function.Native) []const u8 {
        if (std.mem.lastIndexOfScalar(u8, nat.name, '.')) |dot| return nat.name[dot + 1 ..];
        return nat.name;
    }

    /// Render an error *value* (the `pending_error` of a raised `LuaError`) to text,
    /// Lua-style: a string is its own bytes, a number its decimal text (both via
    /// `coerceConcat`), and anything else becomes `(error object is a <type> value)`.
    /// `arena` owns the result.
    pub fn renderErrorValue(ev: Value, arena: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
        var nbuf: [64]u8 = undefined;
        if (coerceConcat(ev, &nbuf)) |bytes| {
            return arena.dupe(u8, bytes);
        } else |_| {
            return arena.dupe(u8, errorObjectText(ev, &nbuf));
        }
    }

    fn errorObjectText(ev: Value, buf: *[64]u8) []const u8 {
        return std.fmt.bufPrint(buf, "(error object is a {s} value)", .{ev.typeName()}) catch unreachable;
    }

    /// The `__tostring` text of `ev`, the pending error nothing caught, or
    /// null when it is a string or a number, or has no `__tostring`. The
    /// handler is guest code and runs protected, above the faulting frames,
    /// which the report still reads: an error in it unwinds back to here,
    /// its own to-be-closed variables closed, and is returned. `ev` is the
    /// pending error again after.
    fn uncaughtToString(self: *Vm, ev: Value) Error!?Value {
        if (strBytes(ev) != null or ev.isNumber()) return null;
        const slot = try self.parkTemp(ev);
        // What faults in there is a new error, so `ev` is not the one in
        // flight meanwhile.
        self.pending_error = null;
        self.reg_top_pending = false;
        defer self.pending_error = self.unparkTemp(slot);
        const entry_depth = self.depth;
        const entry_top = self.stack_top;
        const entry_in_flight = entry_depth > 0 and self.frames[entry_depth - 1].in_flight;
        return self.metaToString(ev) catch |e| {
            const final = self.closeEscaped(entry_depth, e, false);
            self.reg_top_pending = false;
            self.unwindTo(entry_depth, entry_top);
            if (entry_depth > 0) self.frames[entry_depth - 1].in_flight = entry_in_flight;
            return final;
        };
    }

    /// The native at the current call site (the `.call` that invoked the running
    /// native), plus its caller's chunk name and the call line — everything a
    /// "bad argument" message needs, all recovered from live state so the caller
    /// passes none of it. `method` is set when the call site is a method call
    /// (`s:rep(…)`), whose arguments Lua numbers from the one after `self`.
    /// `null` only if there is no resolvable native call site.
    const NativeSite = struct { fname: NativeName, chunk: []const u8, line: u32, located: bool, method: bool = false };

    /// A native's name in a message: `field`, qualified as `module.field`
    /// when `module` is set.
    const NativeName = struct {
        module: []const u8 = "",
        field: []const u8,

        fn dot(self: NativeName) []const u8 {
            return if (self.module.len != 0) "." else "";
        }

        fn precedes(self: NativeName, other: NativeName) bool {
            const len = self.module.len + self.dot().len + self.field.len;
            const other_len = other.module.len + other.dot().len + other.field.len;
            if (len != other_len) return len < other_len;

            for (0..len) |i| {
                const a = self.byteAt(i);
                const b = other.byteAt(i);
                if (a != b) return a < b;
            }
            // Dots in keys can produce identical text with different splits.
            return self.module.len < other.module.len;
        }

        fn byteAt(self: NativeName, i: usize) u8 {
            if (i < self.module.len) return self.module[i];
            if (self.module.len == 0) return self.field[i];
            if (i == self.module.len) return '.';
            return self.field[i - self.module.len - 1];
        }
    };
    fn nativeSite(self: *Vm) ?NativeSite {
        // A native called by a native: by `callValue`, by a native-body
        // coroutine's frame, or by a resumable native's activation (a
        // comparator `table.sort` calls). Named by its qualified name, with
        // no location (Lua's `bad argument #1 to 'string.rep'` under
        // `pcall(string.rep)`).
        if (self.unparkedNative()) |nat| return .{ .fname = self.loadedNativeName(nat), .chunk = "", .line = 0, .located = false };
        if (self.depth > 0 and (self.isNativeBodyFrame(self.depth - 1) or native_act.kindOf(self.frames[self.depth - 1].closure.proto) != null)) {
            const f = &self.frames[self.depth - 1];
            const call = bytecode.callOperandsOf(f.closure.proto.code[f.pc]) orelse return null;
            const callee = self.regGet(f.base + call.a);
            if (!(callee.isHeap() and callee.heapType() == .native)) return null;
            return .{ .fname = self.loadedNativeName(function.Native.fromHeader(callee.asHeap())), .chunk = "", .line = 0, .located = false };
        }
        const cs = self.callSiteAt(1) orelse return null;
        if (cs.pc >= cs.proto.code.len) return null;
        const call = bytecode.callOperandsOf(cs.proto.code[cs.pc]) orelse return null;
        const callee = self.regGet(cs.base + call.a);
        if (!(callee.isHeap() and callee.heapType() == .native)) return null;
        const origin = bc_names.originOf(cs.proto, @intCast(cs.pc), call.a);
        return .{
            .fname = .{ .field = nativeDisplayName(function.Native.fromHeader(callee.asHeap())) },
            .chunk = cs.proto.chunk,
            .line = cs.line,
            .located = true,
            .method = origin != null and origin.?.kind == .method,
        };
    }

    /// Raise Lua's `luaL_argerror` for argument `n` (1-based) with `reason` in
    /// the parentheses: "bad argument #n to 'f' (reason)", prefixed with the
    /// `chunk:line:` of the call site when one is resolvable. At a method call
    /// the number counts from the argument after `self`, and a bad `self` is
    /// "calling 'f' on bad self (reason)". Shared tail of `badArg`/
    /// `badArgReason` so their numbering and location can't drift.
    /// Deterministic: reads only the call site and interns an id-stable string.
    fn raiseBadArg(self: *Vm, n: usize, reason: []const u8) Error {
        const site = self.nativeSite();
        const fname: NativeName = if (site) |s| s.fname else .{ .field = "?" };
        const method = site != null and site.?.method;
        var scratch: MsgScratch = undefined;
        scratch.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const body = if (method and n == 1)
            try std.fmt.allocPrint(a, "calling '{s}{s}{s}' on bad self ({s})", .{ fname.module, fname.dot(), fname.field, reason })
        else
            try std.fmt.allocPrint(a, "bad argument #{d} to '{s}{s}{s}' ({s})", .{ if (method) n - 1 else n, fname.module, fname.dot(), fname.field, reason });
        const full = if (site != null and site.?.located)
            try std.fmt.allocPrint(a, "{s}:{d}: {s}", .{ site.?.chunk, site.?.line, body })
        else
            body;
        self.pending_error = try self.heap.internValue(full);
        return Error.LuaError;
    }

    /// Raise Lua's canonical type-mismatch argument error from inside a native:
    /// `"<chunk:line>: bad argument #<n> to '<fname>' (<expected> expected, got
    /// <type|no value>)"`. `got == null` ⇒ the argument was absent ("no value").
    /// Name + location come from the live call site (`nativeSite`); the caller
    /// supplies only the 1-based index, the expected type, and the offending value.
    pub fn badArg(self: *Vm, n: usize, expected: []const u8, got: ?Value) Error {
        const got_name = if (got) |g| g.typeName() else "no value";
        var scratch: MsgScratch = undefined;
        scratch.init(self.gpa);
        defer scratch.deinit();
        const reason = try std.fmt.allocPrint(scratch.allocator(), "{s} expected, got {s}", .{ expected, got_name });
        return self.raiseBadArg(n, reason);
    }

    /// Argument `i` (0-based) as an integer, read as `luaL_checkinteger` reads
    /// it: an integral float converts, a missing argument or a non-number is
    /// "number expected, got …", and any other float is "number has no integer
    /// representation". The integer case is inline; the rest is out of line.
    pub inline fn intArg(self: *Vm, args: []const Value, i: usize) Error!i64 {
        if (i < args.len and args[i].isInt()) return args[i].asInt();
        if (i >= args.len) return self.badArg(i + 1, "number", null);
        return self.intOfArg(args[i], i + 1);
    }

    /// Optional integer argument `i` (`luaL_optinteger`): absent or nil gives
    /// `default`; anything else is read as `intArg` reads it.
    pub inline fn optIntArg(self: *Vm, args: []const Value, i: usize, default: i64) Error!i64 {
        if (i >= args.len or args[i].isNil()) return default;
        if (args[i].isInt()) return args[i].asInt();
        return self.intOfArg(args[i], i + 1);
    }

    /// A non-integer argument `n` (1-based) as an integer, or its error.
    fn intOfArg(self: *Vm, v: Value, n: usize) Error!i64 {
        if (!v.isFloat()) return self.badArg(n, "number", v);
        return value.floatAsExactInt(v.asFloat()) orelse self.badArgReason(n, "number has no integer representation");
    }

    /// Like `badArg`, but with a free-text reason inside the parentheses (e.g.
    /// "number has no integer representation", "index out of range", "value
    /// expected") instead of the "X expected, got Y" form.
    pub fn badArgReason(self: *Vm, n: usize, reason: []const u8) Error {
        return self.raiseBadArg(n, reason);
    }

    /// A library function's refusal to write a frozen table (doc 76 §5),
    /// located at its caller as an instruction's `ReadonlyTable` is.
    pub fn readonlyError(self: *Vm) Error {
        return self.raiseLocatedError(readonly_message, 1);
    }

    /// Raise `bytes` as the in-flight error value, prepending the `chunk:line:`
    /// location of the call site `level` frames up (Lua's `error(msg, level)`
    /// semantics: `level == 1` is the function that called `error`, `level == 2`
    /// its caller, …). `level == 0` — or no resolvable call site — stores `bytes`
    /// verbatim. Shared with `error()` so the location logic matches `badArg`'s.
    /// Deterministic: reads only the call site and interns an id-stable string.
    pub fn raiseLocatedError(self: *Vm, bytes: []const u8, level: usize) Error {
        const cs = if (level == 0) null else self.callSiteAt(level);
        if (cs) |site| {
            var scratch: MsgScratch = undefined;
            scratch.init(self.gpa);
            defer scratch.deinit();
            const full = try std.fmt.allocPrint(
                scratch.allocator(),
                "{s}:{d}: {s}",
                .{ site.proto.chunk, site.line, bytes },
            );
            self.pending_error = try self.heap.internValue(full);
        } else {
            self.pending_error = try self.heap.internValue(bytes);
        }
        return Error.LuaError;
    }

    /// S-B (design doc 06): every program-visible string is valid UTF-8. Host
    /// inputs (`getenv`/`file_read`/the `arg[]` table) can supply arbitrary
    /// bytes, so the host-input boundary validates here and raises a *catchable*
    /// error on malformed input — mirroring `string.decode`. Determinism: a pure
    /// function of the bytes, and (for the recorded `getenv`/`file_read` effects) called
    /// on the *logged* result, so `record` (fresh intern) and `replay` (re-intern
    /// from the log) validate the identical bytes and raise identically. The error
    /// message embeds no raw bytes (which would itself be a malformed string).
    fn validateHostText(self: *Vm, v: Value) Error!void {
        if (!v.isHeap() or v.heapType() != .string) return; // nil / non-string: nothing to check
        const s = string.String.fromHeader(v.asHeap()).bytes();
        if (!std.unicode.utf8ValidateSlice(s))
            return self.raiseLocatedError("host input is not valid UTF-8", 1);
    }

    /// Located fault text and source span without walking `backtraceFrames`.
    /// Shared by `describeFault` and `synthErrorText` (doc 76 §6.5 D11) so a
    /// bare runtime fault caught by `pcall` never allocates a `[]FaultFrame`.
    fn faultSummary(self: *Vm, err: Error, arena: std.mem.Allocator) std.mem.Allocator.Error!Fault {
        // Doc 65 §4.5, §4.4: recording-level faults, not a place in the
        // program; the message is the whole report (`self_located`).
        if (err == Error.EffectLogLimit) return .{
            .message = try std.fmt.allocPrint(
                arena,
                "the effect log reached its limit of {d} bytes; raise the limit (--effect-log-limit <bytes>, 0 for none)",
                .{self.effect_log_limit},
            ),
            .self_located = true,
        };
        if (err == Error.ProcNotRecordable) return .{
            .message = try arena.dupe(u8, "this proc.run inherits the terminal's stdio, which a recording cannot replay; capture or discard it, or run without --emit-effects"),
            .self_located = true,
        };
        if (err == Error.IoErrorModeMismatch) return .{
            .message = try arena.dupe(u8, "the recording was made under the other io error mode (--lua-io-errors); replay it under the same mode"),
            .self_located = true,
        };
        if (err == Error.DebugTerminated) return .{
            .message = try arena.dupe(u8, "the debugger ended the program"),
            .self_located = true,
        };
        if (err == Error.DebugRewind) return .{
            .message = try arena.dupe(u8, "the debugger moved the program back"),
            .self_located = true,
        };
        if (err == Error.GuestCallRefused) return .{
            .message = try arena.dupe(u8, "an MH_FN_PURE host function cannot run guest code (a metamethod was reached)"),
            .self_located = true,
        };
        if (err == Error.Interrupted) return .{
            .message = try arena.dupe(u8, "interrupted"),
            .self_located = true,
        };
        // Doc 65 §7: not a fault; a host that reports it anyway says what
        // happened.
        if (err == Error.Exit) return .{
            .message = try std.fmt.allocPrint(arena, "the program called os.exit({d})", .{self.exit_status}),
            .self_located = true,
        };
        // A raised Lua value (`error`/`assert`/`badArg`): the value *is* the
        // message, already self-located, so the reporter must not append a second
        // location. The leaf frame is the raiser's caller — `callSiteAt(1)` gives
        // its line for the traceback header. With no frame (an embedder called
        // `error` itself) the value is all there is: no line, no frames.
        if (err == Error.LuaError) {
            const captured = self.uncaught_fault;
            const cs = if (captured == null) self.callSiteAt(1) else null;
            const message = if (self.pending_error) |ev|
                try renderErrorValue(ev, arena)
            else
                try arena.dupe(u8, "error");
            return .{
                .message = message,
                .chunk = if (captured) |uf| uf.chunk else if (cs) |c| c.proto.chunk else "?",
                .proto_id = if (captured) |uf| uf.proto_id else if (cs) |c| c.proto.id else 0,
                .line = if (captured) |uf| uf.line else if (cs) |c| c.line else 0,
                .start = if (captured) |uf| uf.start else if (cs) |c| c.span.start else 0,
                .end = if (captured) |uf| uf.end else if (cs) |c| c.span.end else 0,
                .self_located = true,
            };
        }
        // No frame (e.g. main chunk too big for the stack) → just the error name.
        if (self.depth == 0) return .{ .message = try arena.dupe(u8, @errorName(err)) };

        const frame = &self.frames[self.depth - 1];
        const proto = frame.closure.proto;
        const pc = frame.pc;
        if (pc >= proto.code.len) return .{ .message = try arena.dupe(u8, @errorName(err)) };

        const instr = proto.code[pc];
        const regs = self.frameWindow(frame.base, proto.num_registers);
        const span: bytecode.Span = if (pc < proto.spans.len) proto.spans[pc] else .{};
        const line = span.line;
        // `faultVarInfo`'s suffix, when it fits.
        var info_buf: [256]u8 = undefined;
        var cmp_buf: [arith.compare_fault_max]u8 = undefined;

        const message: []const u8 = switch (err) {
            Error.StackOverflow => try arena.dupe(u8, "stack overflow"),
            Error.DivisionByZero => try arena.dupe(u8, "attempt to perform integer division or modulo by zero"),
            Error.MetatableChainLoop => try arena.dupe(u8, "'__index' chain too long; possible loop"),
            Error.ForStepZero => try arena.dupe(u8, "'for' step is zero"),
            Error.ReadonlyTable => try arena.dupe(u8, readonly_message),
            Error.GlobalDefined => try std.fmt.allocPrint(arena, "global '{s}' already defined", .{string.String.fromHeader(proto.constants[instr.b].asHeap()).bytes()}),
            Error.NonClosable => try std.fmt.allocPrint(arena, "variable '{s}' got a non-closable value", .{if (instr.op == .tfor_prep)
                "(for state)"
            else
                string.String.fromHeader(proto.constants[instr.b].asHeap()).bytes()}),
            // Doc 66 P3: the register and constant forms alike, over the
            // operands in source order.
            else => if (bytecode.arithFormOf(instr.op)) |f| blk: {
                const o = arithOperandValues(proto, regs, instr, f.shape);
                break :blk switch (f.base) {
                    // Bitwise ops want an integer operand: a float (no integer
                    // form) and a non-number get distinct Lua-5.4-shaped messages.
                    .band, .bor, .bxor, .shl, .shr, .sar => try bitwiseFaultMessage(arena, firstNonInteger(o[0], o[1])),
                    else => try std.fmt.allocPrint(
                        arena,
                        "attempt to perform arithmetic on a {s} value",
                        .{firstNonNumber(o[0], o[1]).typeName()},
                    ),
                };
            } else switch (instr.op) {
                .neg => try std.fmt.allocPrint(arena, "attempt to perform arithmetic on a {s} value", .{regs.get(instr.b).typeName()}),
                .bnot => try bitwiseFaultMessage(arena, regs.get(instr.b)),
                .len => try std.fmt.allocPrint(arena, "attempt to get length of a {s} value", .{regs.get(instr.b).typeName()}),
                .concat => try std.fmt.allocPrint(arena, "attempt to concatenate a {s} value", .{firstNonConcatable(regs.get(instr.b), regs.get(instr.c)).typeName()}),
                // Lua compiles `x > y` as `y < x`, so 5.4 names a `>`/`>=`'s
                // right operand first, whichever side of the source held it.
                .lt, .le, .jlt, .jle => try arena.dupe(u8, arith.compareFaultText(&cmp_buf, regs.get(instr.b), regs.get(instr.c))),
                .gt, .ge, .jgt, .jge => try arena.dupe(u8, arith.compareFaultText(&cmp_buf, regs.get(instr.c), regs.get(instr.b))),
                .jlt_k, .jle_k => try arena.dupe(u8, arith.compareFaultText(&cmp_buf, regs.get(instr.b), proto.constants[instr.c])),
                .jgt_k, .jge_k => try arena.dupe(u8, arith.compareFaultText(&cmp_buf, proto.constants[instr.c], regs.get(instr.b))),
                // Lua 5.4's `forprep` wording, first non-number in operand order.
                .for_prep => try arena.dupe(u8, if (!regs.get(instr.a).isNumber())
                    "'for' initial value must be a number"
                else if (!regs.get(instr.a + 1).isNumber())
                    "'for' limit must be a number"
                else
                    "'for' step must be a number"),
                // The container is a register in all four forms; the field
                // forms' key is a constant.
                .get_index, .get_field => blk: {
                    const key = if (instr.op == .get_field) proto.constants[instr.c] else regs.get(instr.c);
                    break :blk try self.indexFaultMessage(arena, &info_buf, proto, pc, instr.b, regs.get(instr.b), key, false);
                },
                .set_index, .set_field => blk: {
                    const key = if (instr.op == .set_field) proto.constants[instr.b] else regs.get(instr.b);
                    break :blk try self.indexFaultMessage(arena, &info_buf, proto, pc, instr.a, regs.get(instr.a), key, true);
                },
                // `R[a] = R[b][R[c]][R[aux]]` and `R[a][R[b]][R[c]] = R[aux]`:
                // the fault is the first step's, or the second's on the
                // middle value, which no register holds.
                .get_index2, .set_index2 => blk: {
                    const store = instr.op == .set_index2;
                    const outer_reg: u16 = if (store) instr.a else instr.b;
                    const outer = regs.get(outer_reg);
                    const key1 = regs.get(if (store) instr.b else instr.c);
                    const key2 = regs.get(if (store) instr.c else @as(u16, @intCast(instr.aux)));
                    const mid: Value = switch (self.probeIndex(outer, key1, false)) {
                        .found => |v| v,
                        .grid_row => |in_range| if (in_range) break :blk try arena.dupe(u8, @errorName(err)) else Value.nil(),
                        .not_indexable, .bad_key => break :blk try self.indexFaultMessage(arena, &info_buf, proto, pc, outer_reg, outer, key1, false),
                        // A functional `__index` produced the middle value;
                        // its second step kept what it faulted on.
                        .unknown => if (self.fused_fault) |ff| {
                            if (ff.call_seq != frame.call_seq) break :blk try arena.dupe(u8, @errorName(err));
                            if (ff.bad_key) |m| break :blk try arena.dupe(u8, m);
                            break :blk try std.fmt.allocPrint(arena, "attempt to index a {s} value", .{ff.type_name});
                        } else break :blk try arena.dupe(u8, @errorName(err)),
                    };
                    break :blk if (store)
                        try self.indexFaultMessage(arena, &info_buf, proto, pc, null, mid, key2, true)
                    else
                        try self.indexFaultMessage(arena, &info_buf, proto, pc, null, mid, key2, false);
                },
                // Doc 66 P1: an `itern` faults only in the call it makes.
                .call, .itern => blk: {
                    // A native runs inline (no child frame), so when one returns a
                    // bare fault the leaf instruction is the `.call` to it — the
                    // callee is perfectly callable. Name it generically instead of
                    // the misleading "attempt to call". Detailed per-argument
                    // messages come from `Vm.badArg` (which raises `LuaError`, so it
                    // never reaches this non-LuaError arm). A genuine non-callable
                    // (nil/number/…) keeps the real "attempt to call a X value".
                    const callee_reg = bytecode.callOperandsOf(instr).?.a;
                    const callee = regs.get(callee_reg);
                    if (callee.isHeap() and callee.heapType() == .native and err == Error.TypeError)
                        break :blk try std.fmt.allocPrint(arena, "bad argument to '{s}'", .{nativeDisplayName(function.Native.fromHeader(callee.asHeap()))});
                    if (callee.isHeap() and (callee.heapType() == .native or callee.heapType() == .function))
                        break :blk try arena.dupe(u8, @errorName(err));
                    // An `itern`'s callee is the generic `for`'s iterator,
                    // which Lua does not name either.
                    const info = if (instr.op == .call) try self.faultVarInfo(arena, &info_buf, proto, pc, callee_reg, callee) else "";
                    break :blk try std.fmt.allocPrint(arena, "attempt to call a {s} value{s}", .{ callee.typeName(), info });
                },
                else => try arena.dupe(u8, @errorName(err)),
            },
        };

        // Doc 68 §5.1: a fault in a resumable native's activation (a call it
        // made that could not be made) is the native's, so it is located
        // where the native was called, as any native's fault is.
        if (native_act.kindOf(proto) != null and self.depth >= 2) {
            const site = self.siteOf(self.depth - 2);
            return .{ .message = message, .chunk = site.proto.chunk, .proto_id = site.proto.id, .line = site.line, .start = site.span.start, .end = site.span.end };
        }
        return .{ .message = message, .chunk = proto.chunk, .proto_id = proto.id, .line = line, .start = span.start, .end = span.end };
    }

    /// Build a located, human-readable description of a runtime error, read from
    /// the un-popped top frame (`exec` does not unwind `self.frames` on error —
    /// see the `frame.pc = cur_pc` sync in `exec`). The faulting instruction's
    /// opcode and live operand *values* tell us the operation and the offending
    /// type; its `Proto.spans[pc]` gives the source range and line.
    ///
    /// Call only immediately after `run`/`exec` returned `err`: it inspects live
    /// registers, so nothing must have executed since. `arena` owns the returned
    /// message.
    pub fn describeFault(self: *Vm, err: Error, arena: std.mem.Allocator) std.mem.Allocator.Error!Fault {
        var out = try self.faultSummary(err, arena);
        switch (err) {
            Error.EffectLogLimit,
            Error.ProcNotRecordable,
            Error.IoErrorModeMismatch,
            Error.DebugTerminated,
            Error.DebugRewind,
            Error.GuestCallRefused,
            Error.Exit,
            => return out,
            Error.LuaError => {
                out.frames = if (self.uncaught_fault) |uf|
                    try arena.dupe(FaultFrame, uf.frames)
                else
                    try self.backtraceFrames(arena, .running);
                return out;
            },
            Error.Interrupted => {
                out.frames = try self.backtraceFrames(arena, .running);
                return out;
            },
            else => {
                if (self.depth > 0 and self.frames[self.depth - 1].pc < self.frames[self.depth - 1].closure.proto.code.len) {
                    out.frames = try self.backtraceFrames(arena, .running);
                }
                return out;
            },
        }
    }

    /// `Vm.fused_fault`: the activation that faulted, and the message's
    /// subject: Lua's text for a bad key, else the type of the value that
    /// could not be indexed.
    const FusedFault = struct {
        call_seq: u64,
        bad_key: ?[]const u8,
        type_name: []const u8,
    };

    /// What `indexGet` (`store` false) or `indexSet` (true) of
    /// `container[key]` trips over, found without running anything: the raw
    /// walk of the `__index`/`__newindex` chain of tables those take.
    const IndexProbe = union(enum) {
        /// A read's value (a store would not fault here).
        found: Value,
        /// A value with no `__index`/`__newindex` that is not a table;
        /// `first` when it is `container` itself.
        not_indexable: struct { v: Value, first: bool },
        /// A store of a nil or NaN key into a table: Lua's message.
        bad_key: []const u8,
        /// A grid `container`, which only the fused ops read: whether `key`
        /// names one of its rows.
        grid_row: bool,
        /// The walk reaches a functional metamethod, a grid past the first
        /// step, or the chain limit.
        unknown,
    };

    fn probeIndex(self: *Vm, container: Value, key: Value, comptime store: bool) IndexProbe {
        const name = if (store) self.mm.newindex else self.mm.index;
        var cur = container;
        var hops: usize = 0;
        while (hops < max_metatable_chain) : (hops += 1) {
            if (cur.isRowView()) return .unknown;
            const is_table = cur.isHeap() and cur.heapType() == .table;
            if (is_table) {
                const t = table.Table.fromHeader(cur.asHeap());
                // `Table.get` on a grid would mint a row view.
                if (t.array.isGrid()) {
                    if (hops > 0) return .unknown;
                    const k = table.normalizeKey(key);
                    return .{ .grid_row = k.isInt() and k.asInt() >= 1 and k.asInt() <= @as(i64, @intCast(t.array.gridRows())) };
                }
                const raw = t.get(key);
                if (!raw.isNil()) return .{ .found = raw };
            }
            const handler = self.metamethod(cur, name);
            if (handler.isNil()) {
                if (!is_table) return .{ .not_indexable = .{ .v = cur, .first = hops == 0 } };
                if (store) {
                    if (key.isNil()) return .{ .bad_key = "table index is nil" };
                    if (key.isFloat() and std.math.isNan(key.asFloat())) return .{ .bad_key = "table index is NaN" };
                }
                return .{ .found = Value.nil() };
            }
            if (isFunction(handler)) return .unknown;
            cur = handler;
        }
        return .unknown;
    }

    /// The message for a faulted `container[key]` read or store: Lua's
    /// "table index is nil"/"NaN" for a bad key, else "attempt to index a
    /// <type> value" naming what the chain reached, with `varinfo` when that
    /// is `container` in register `reg`. Without a probe answer, the
    /// container's type. Inline, and the probe skipped for a non-table with
    /// no metatable (its own first step's answer): out of line and probing,
    /// an `x.y` on nil cost ~150 instructions more per caught fault.
    inline fn indexFaultMessage(self: *Vm, arena: std.mem.Allocator, info_buf: []u8, proto: *const bytecode.Proto, pc: usize, reg: ?u16, container: Value, key: Value, comptime store: bool) std.mem.Allocator.Error![]const u8 {
        var v = container;
        var first = true;
        const plain = !(container.isHeap() and container.heapType() == .table) and self.metatableOf(container) == null;
        if (!plain) switch (self.probeIndex(container, key, store)) {
            .bad_key => |m| return arena.dupe(u8, m),
            .not_indexable => |n| {
                v = n.v;
                first = n.first;
            },
            .found, .grid_row, .unknown => {},
        };
        const info = if (!first) "" else if (reg) |r| try self.faultVarInfo(arena, info_buf, proto, pc, r, v) else "";
        return std.fmt.allocPrint(arena, "attempt to index a {s} value{s}", .{ v.typeName(), info });
    }

    /// The suffix naming the faulting value, as Lua 5.4's `varinfo` does
    /// (" (global 'foo')", " (field 'open')", " (method 'read')"), or "".
    /// A nil that a system group would have installed says so (doc 65 Q10):
    /// " (field 'open'; io.open needs the 'files' system interface, which
    /// this VM does not have)". Formatted into `buf` (a caught fault in a
    /// loop pays for this every time), or into `arena` when it does not fit.
    fn faultVarInfo(self: *Vm, arena: std.mem.Allocator, buf: []u8, proto: *const bytecode.Proto, pc: usize, reg: u16, v: Value) std.mem.Allocator.Error![]const u8 {
        const o = bc_names.originOf(proto, @intCast(pc), reg) orelse return "";
        const kind = @tagName(o.kind);
        if (v.isNil()) if (self.absentSystemMember(o)) |groups| {
            // At most two groups install any one name.
            var names: [2][]const u8 = .{ "", "" };
            var n: usize = 0;
            for (std.enums.values(system.Group)) |g| {
                if (!groups.has(g)) continue;
                std.debug.assert(n < names.len);
                names[n] = @tagName(g);
                n += 1;
            }
            const sep = if (o.table_global != null) "." else "";
            return concatInto(arena, buf, &.{
                " (",                        kind,     " '",                                 o.name,         "'; ",
                o.table_global orelse "",    sep,      o.name,                               " needs the '", names[0],
                if (n > 1) "' or '" else "", names[1], "' " ++ missing_system_phrase ++ ")",
            });
        };
        return concatInto(arena, buf, &.{ " (", kind, " '", o.name, "')" });
    }

    /// `parts` joined, in `buf` when they fit, else in `arena`.
    fn concatInto(arena: std.mem.Allocator, buf: []u8, parts: []const []const u8) std.mem.Allocator.Error![]const u8 {
        var len: usize = 0;
        for (parts) |p| len += p.len;
        const out = if (len <= buf.len) buf[0..len] else try arena.alloc(u8, len);
        var k: usize = 0;
        for (parts) |p| {
            @memcpy(out[k..][0..p.len], p);
            k += p.len;
        }
        return out;
    }

    /// The tail of the message `faultVarInfo` gives a member of a system
    /// group this VM lacks. The visualiser keys its "can't compare" verdict
    /// on it (doc 65 Q10, `viz/src/diff.ts`), so keep the two in step.
    pub const missing_system_phrase = "system interface, which this VM does not have";

    /// What a system group installs, by name: its natives (from
    /// `base_natives`) and the values that are not natives. `module` is null
    /// for a global.
    pub const SystemMember = struct { module: ?[]const u8, name: []const u8, groups: system.Groups };
    pub const system_members = blk: {
        var n: usize = 0;
        for (base_natives) |bn| n += @intFromBool(bn.groups != system.Groups.none);
        const values = [_]SystemMember{
            .{ .module = "io", .name = "stdin", .groups = .{ .stdio = true } },
        };
        var t: [n + values.len]SystemMember = undefined;
        var k: usize = 0;
        for (base_natives) |bn| {
            if (bn.groups == system.Groups.none) continue;
            t[k] = .{ .module = bn.module, .name = if (bn.module != null) bn.field.? else bn.name, .groups = bn.groups };
            k += 1;
        }
        for (values) |v| {
            t[k] = v;
            k += 1;
        }
        break :blk t;
    };

    /// The groups that would install what `o` names, when none of them is
    /// enabled in this VM; null for a name no group installs, or one whose
    /// group is on (the program removed it itself).
    fn absentSystemMember(self: *const Vm, o: bc_names.Origin) ?system.Groups {
        // A field of a table that is not a global (`t.open`) is no member.
        const module: ?[]const u8 = if (o.kind == .global) null else o.table_global orelse return null;
        for (system_members) |sm| {
            if ((sm.module == null) != (module == null)) continue;
            if (module) |m| if (!std.mem.eql(u8, sm.module.?, m)) continue;
            if (!std.mem.eql(u8, sm.name, o.name)) continue;
            return if (sm.groups.overlaps(self.system_groups)) null else sm.groups;
        }
        return null;
    }

    /// Walk the live call stack into `FaultFrame` rows, **deepest-first** (leaf at
    /// index 0). `exec` does not unwind `self.frames` on error or suspend, so every
    /// live frame is intact when this is called. The leaf's pc is its pending /
    /// faulting instruction; a parent's pc is the *resume cursor* — one past its
    /// outgoing `call` (set at the call site before pushing the child) — so its
    /// call-site instruction is `pc -| 1` — unless it is in flight (doc 61 §4.2:
    /// a metamethod or a native's callback re-entered from inside its own
    /// instruction, which `pc` names). Shared by `describeFault` (runtime
    /// errors), `debug.traceback` and the replay driver (per-step backtrace),
    /// so the leaf-vs-call-site logic can never drift. With `.chain`, the
    /// stacks of the running coroutine's resumers follow its own, each topped
    /// by its resume's call. `arena` owns the returned slice.
    pub fn backtraceFrames(self: *Vm, arena: std.mem.Allocator, scope: BacktraceScope) std.mem.Allocator.Error![]FaultFrame {
        var n: usize = self.depth;
        if (scope == .chain) {
            var t = self.current;
            while (t) |x| : (t = x.resumer) n += coroutine.savedOf(self, x.resumer).depth;
        }
        const frames = try arena.alloc(FaultFrame, n);
        var at = self.contextFrames(frames, self.frames[0..self.depth], true, self.current);
        if (scope == .chain) {
            var t = self.current;
            while (t) |x| : (t = x.resumer) {
                const saved = coroutine.savedOf(self, x.resumer);
                at += self.contextFrames(frames[at..], saved.frames[0..saved.depth], false, x.resumer);
            }
        }
        std.debug.assert(at == n);
        return frames;
    }

    /// `backtraceFrames` of one stack, `frames` (bottom first), into `out`,
    /// deepest-first; the stack is `thread`'s (null = the main one), running
    /// when `live`. Returns how many rows it wrote.
    /// Doc 86 §4: what the call that entered `frames[i]` called its callee,
    /// as Lua's `funcnamefromcall` names a frame: a local, an upvalue, a
    /// global, a field or a method. Only when that call is the parent's own
    /// `.call` of this frame: a parent `in_flight` is inside a native or a
    /// metamethod, whose callee is not this frame; a frame `pcall` or
    /// `xpcall` protects was pushed in place of the native the parent
    /// called; and a parent that is not a Lua frame has no call
    /// instruction. Null when no name can be proven.
    fn callSiteName(frames: []const CallFrame, i: usize) ?[]const u8 {
        if (i == 0 or frames[i].ctl.protect != .none) return null;
        const parent = &frames[i - 1];
        if (parent.in_flight or parent.pc == 0) return null;
        const pp = parent.closure.proto;
        if (pp.system or pp.id == coroutine.native_body_proto_id or native_act.kindOf(pp) != null) return null;
        const at = parent.pc - 1;
        if (at >= pp.code.len) return null;
        const call = bytecode.callOperandsOf(pp.code[at]) orelse return null;
        const o = bc_names.originOf(pp, @intCast(at), call.a) orelse return null;
        return o.name;
    }

    pub const SetPackageMapError = pkg_map.ValidateError || error{
        PackageMapAlreadySet,
        PackageMapLocked,
        PackageMapMismatch,
        OutOfMemory,
    };

    /// Doc 92 §5.5: install a validated, VM-owned copy of `map` and optional
    /// package file `reader`. May be called at most once, before any guest code
    /// runs or recording starts, and can never be replaced or cleared.
    ///
    /// Exception (L4): a VM restored from a keyframe already carries its
    /// package map with no reader; the host may call `setPackageMap` once with
    /// an equal map and a non-null `reader` to attach it (a different map fails
    /// with `error.PackageMapMismatch`).
    pub fn setPackageMap(self: *Vm, map: pkg_map.PackageMap, reader: ?pkg_map.PackageReader) SetPackageMapError!void {
        if (self.pkg_map_restored and self.package_reader == null) {
            try pkg_map.validate(self.gpa, map);
            var owned = try pkg_map.clone(self.gpa, map);
            defer owned.deinit();
            if (!pkg_map.eql(self.pkg_map, owned.map)) return error.PackageMapMismatch;
            const r = reader orelse return error.PackageMapAlreadySet;
            self.package_reader = r;
            self.pkg_map_restored = false;
            return;
        }
        if (self.pkg_map_set) return error.PackageMapAlreadySet;
        if (self.pkg_map_locked or self.safepoint_seq > 0 or self.depth > 0 or
            self.loaded_chunks.items.len > 0 or self.effect_log.entries.items.len > 0)
        {
            return error.PackageMapLocked;
        }
        try pkg_map.validate(self.gpa, map);
        var owned = try pkg_map.clone(self.gpa, map);
        errdefer owned.deinit();
        if (self.effect_mode != .replay) {
            try self.effect_log.setPackageMap(self.gpa, owned.map);
        }
        self.pkg_map_owned = owned;
        self.pkg_map = self.pkg_map_owned.?.map;
        self.package_reader = reader;
        self.pkg_map_set = true;
        self.pkg_resolved.clear(self.gpa);
    }

    /// Internal: install a keyframe's validated `PackageMap` during restore.
    /// Marks the map as restored so the host may attach a reader once with an
    /// equal map (L4), and locks against installing a different map.
    pub fn installRestoredPackageMap(self: *Vm, map: pkg_map.PackageMap) (pkg_map.ValidateError || std.mem.Allocator.Error)!void {
        try pkg_map.validate(self.gpa, map);
        var owned = try pkg_map.clone(self.gpa, map);
        errdefer owned.deinit();
        if (self.effect_mode != .replay) {
            try self.effect_log.setPackageMap(self.gpa, owned.map);
        }
        if (self.pkg_map_owned) |*old| old.deinit();
        self.pkg_map_owned = owned;
        self.pkg_map = self.pkg_map_owned.?.map;
        self.package_reader = null;
        self.pkg_map_set = true;
        self.pkg_map_restored = true;
        self.pkg_map_locked = true;
        self.pkg_resolved.clear(self.gpa);
    }

    fn adoptValidatedPackageMap(self: *Vm, map: pkg_map.PackageMap) std.mem.Allocator.Error!void {
        if (std.debug.runtime_safety) pkg_map.validate(self.gpa, map) catch unreachable;
        const owned = try pkg_map.clone(self.gpa, map);
        if (self.pkg_map_owned) |*old| old.deinit();
        self.pkg_map_owned = owned;
        self.pkg_map = self.pkg_map_owned.?.map;
        self.package_reader = null;
        self.pkg_map_set = true;
        self.pkg_resolved.clear(self.gpa);
    }

    /// Doc 92 §5.1: owner id of the nearest mahina function on the active call
    /// stack (walking past builtins, native activations, system protos, and
    /// coroutine native-body frames, and continuing into enclosing resumers).
    /// Returns `pkg_map.project_owner` (0) when no mahina function is present.
    pub fn callerOwner(self: *const Vm) pkg_map.OwnerId {
        if (findMahinaOwner(self.frames[0..self.depth])) |o| return o;
        if (self.current) |cur| {
            var t: ?*const coroutine.Thread = cur;
            while (t) |x| : (t = x.resumer) {
                const saved = if (x.resumer) |r| &r.saved else &self.main_saved;
                if (findMahinaOwner(saved.frames[0..saved.depth])) |o| return o;
            }
        }
        return pkg_map.project_owner;
    }

    fn findMahinaOwner(frames: []const CallFrame) ?pkg_map.OwnerId {
        var i: usize = frames.len;
        while (i > 0) {
            i -= 1;
            const fp = frames[i].closure.proto;
            if (fp.id == coroutine.native_body_proto_id) continue;
            if (native_act.kindOf(fp) != null) continue;
            if (fp.system) continue;
            return fp.owner;
        }
        return null;
    }

    pub fn contextFrames(self: *const Vm, out: []FaultFrame, frames: []const CallFrame, live: bool, thread: ?*const coroutine.Thread) usize {
        const tid: u32 = if (thread) |t| t.header.id else 0;
        for (frames, 0..) |*f, i| {
            const fp = f.closure.proto;
            const row = &out[frames.len - 1 - i];
            if (fp.id == coroutine.native_body_proto_id) {
                // Only a coroutine's bottom frame runs it, for its body.
                const nm = self.loadedNativeName(function.Native.fromHeader(thread.?.body.asHeap()));
                row.* = .{ .name = nm.field, .module = nm.module, .chunk = "[C]", .proto_id = fp.id, .native = true, .thread = tid };
                continue;
            }
            if (native_act.kindOf(fp)) |kind| {
                // Doc 68 §5.1: the native the activation runs.
                row.* = .{ .name = fp.name, .module = native_act.moduleOf(kind), .chunk = "[C]", .proto_id = fp.id, .native = true, .thread = tid };
                continue;
            }
            if (fp.system) {
                // Doc 73 §7: the task library stands for natives.
                row.* = .{ .name = fp.name, .module = "task", .chunk = "[C]", .proto_id = fp.id, .native = true, .thread = tid };
                continue;
            }
            const fpc: usize = if ((live and i == frames.len - 1) or f.in_flight) f.pc else f.pc -| 1;
            const fspan: bytecode.Span = if (fpc < fp.spans.len) fp.spans[fpc] else .{};
            row.* = .{
                .name = if (std.mem.eql(u8, fp.name, bytecode.anonymous_name)) callSiteName(frames, i) orelse fp.name else fp.name,
                .chunk = fp.chunk,
                .main_chunk = fp.main_chunk,
                .proto_id = fp.id,
                .line = fspan.line,
                .start = fspan.start,
                .end = fspan.end,
                .thread = tid,
            };
        }
        return frames.len;
    }

    /// Doc 73: the suspended coroutines' call chains, for the step debugger,
    /// oldest first: each stopped at its yield, or not yet started (`frames`
    /// then holds its body alone, at its first instruction). The list may hold coroutines
    /// no longer reachable that the next collection frees. A walk of the
    /// heap, made once per replay step. `arena` owns the result.
    pub fn suspendedCoroutines(self: *Vm, arena: std.mem.Allocator) std.mem.Allocator.Error![]SuspendedCoroutine {
        var list: std.ArrayList(SuspendedCoroutine) = .empty;
        var it = self.heap.objects;
        while (it) |h| : (it = h.next) {
            if (h.type != .thread) continue;
            const t = coroutine.Thread.fromHeader(h);
            if (t.status != .suspended or t.stack == null) continue;
            const frames = try arena.alloc(FaultFrame, @max(t.saved.depth, 1));
            if (t.saved.depth > 0) {
                _ = self.contextFrames(frames, t.saved.frames[0..t.saved.depth], false, t);
            } else if (t.body.heapType() == .native) {
                const nm = self.loadedNativeName(function.Native.fromHeader(t.body.asHeap()));
                frames[0] = .{ .name = nm.field, .module = nm.module, .chunk = "[C]", .native = true, .thread = h.id };
            } else {
                // Located at the body's first instruction.
                const fp = Closure.fromHeader(t.body.asHeap()).proto;
                const sp: bytecode.Span = if (fp.spans.len > 0) fp.spans[0] else .{};
                frames[0] = .{ .name = fp.name, .chunk = fp.chunk, .main_chunk = fp.main_chunk, .proto_id = fp.id, .line = sp.line, .start = sp.start, .end = sp.end, .thread = h.id };
            }
            try list.append(arena, .{ .id = h.id, .started = t.saved.depth > 0, .frames = frames });
        }
        std.mem.sort(SuspendedCoroutine, list.items, {}, struct {
            fn lt(_: void, a: SuspendedCoroutine, b: SuspendedCoroutine) bool {
                return a.id < b.id;
            }
        }.lt);
        return list.toOwnedSlice(arena);
    }

    /// Push a new activation onto the explicit call stack and make it the top
    /// frame. The single chokepoint for both the main chunk (`run`) and nested
    /// `call`s, so the depth/stack bounds and the `stack_top` raise are enforced
    /// in one place. **Raises `stack_top` to cover the new window atomically with
    /// the push**, so the very next safepoint scans the callee's registers — the
    /// caller must therefore have already written any argument values into that
    /// window (a straight-line, allocation-free stretch) before calling this.
    pub fn pushFrame(self: *Vm, closure: *const Closure, base: usize, ret_dest: u16, ret_count: u16) Error!void {
        return self.pushFrameVararg(closure, base, ret_dest, ret_count, 0, 0);
    }

    /// `pushFrame` plus an explicit varargs cursor (`.call` computes it for vararg
    /// callees; everyone else uses the zero defaults via `pushFrame`).
    pub fn pushFrameVararg(self: *Vm, closure: *const Closure, base: usize, ret_dest: u16, ret_count: u16, varargs_base: usize, varargs_count: usize) Error!void {
        if (self.depth >= self.depthLimit()) return Error.StackOverflow;
        // Doc 21: a frame push implies the cut is already invalid — every
        // execution path reaching here started at a cold boundary that nulled
        // it (`beginTopLevelEpoch` for run/start, `callValue` entry for host
        // reentry, and an exec-resume implies a suspended VM that never
        // finished, so no cut was ever published). Assert the invariant
        // instead of paying a per-call store in the dispatch hot path.
        std.debug.assert(self.final_cut == null);

        const nreg = closure.proto.num_registers;
        if (base + nreg > self.regCapacity()) return Error.StackOverflow;
        self.pushFrameTrusted(closure, nreg, base, ret_dest, ret_count, varargs_base, varargs_count);
        self.trace.setRegionContext(self.depth, self.frames[self.depth - 1].call_seq);
        self.syncRegionCallerContext();
    }

    /// The trusted core of `pushFrameVararg` for `callValue`'s two closure
    /// arms: the caller has ALREADY proven `depth < max_call_depth` and
    /// `base + nreg <= regCapacity()` (it had to, to lay out the callee
    /// window first), and the very next thing it does re-derives the region
    /// context (the host-entry `ExecState` build / `reloadTopFrame`), so
    /// neither check nor the context store is repeated here. Cold callers
    /// (`run`, keyframe restore) go through the checked `pushFrameVararg`
    /// above, which also publishes the region context. The `.call` opcode
    /// arm (`enterCallee`) pushes through `pushFrameImage`, which this
    /// wraps. On 2026-10-01 inlining the push into `.call` cost scalar ~4%
    /// wall from code placement alone. Doc 69 P3 (2026-10-23) re-measured it
    /// with the rest of P3: scalar ~−3% cycles, recursive-fib −24%.
    /// The frame's code cache comes from the closure's memo, as `.call`'s
    /// does, so a host's callback hashes for its image once, not once per
    /// call.
    pub inline fn pushFrameTrusted(self: *Vm, closure: *const Closure, nreg: usize, base: usize, ret_dest: u16, ret_count: u16, varargs_base: usize, varargs_count: usize) void {
        const code = self.closureCode(closure, closure.proto);
        self.pushFrameImage(closure, nreg, base, ret_dest, ret_count, varargs_base, varargs_count, code, self.trace.registry.entry_registry.image_gen);
    }

    /// `pushFrameTrusted` with the frame's doc-20 code cache filled: `code`
    /// is `closure`'s image at generation `code_gen`.
    inline fn pushFrameImage(self: *Vm, closure: *const Closure, nreg: usize, base: usize, ret_dest: u16, ret_count: u16, varargs_base: usize, varargs_count: usize, code: []const Instr, code_gen: u64) void {
        std.debug.assert(self.final_cut == null);
        std.debug.assert(self.depth < self.depthLimit());
        std.debug.assert(base + nreg <= self.regCapacity());
        const call_seq = self.next_call_seq;
        if (call_seq == std.math.maxInt(u64)) @panic("VM call_seq space exhausted");
        self.next_call_seq = call_seq + 1;
        self.frames[self.depth] = .{
            .closure = closure,
            .call_seq = call_seq,
            .base = base,
            .pc = 0,
            .ret_dest = ret_dest,
            .ret_count = ret_count,
            .varargs_base = varargs_base,
            .varargs_count = varargs_count,
            .code_cache = code,
            .code_cache_gen = code_gen,
        };
        self.depth += 1;
        self.stack_top = base + nreg;
    }

    /// Drop transient region accounting for every physical activation destroyed
    /// by an explicit depth restore (pcall/xpcall unwind). Call before publishing
    /// the smaller depth so the dying frames' activation ids are still available.
    pub fn dropRegionActivationsFromDepth(self: *Vm, new_depth: u32) void {
        if (new_depth > self.depth) @panic("region activation unwind raised depth");
        var i = self.depth;
        while (i > new_depth) {
            i -= 1;
            self.trace.dropRegionActivation(self.frames[i].call_seq);
        }
        if (new_depth > 0)
            self.trace.setRegionContext(new_depth, self.frames[new_depth - 1].call_seq);
        if (new_depth >= 2) {
            self.trace.region_policy.setCallerContext(new_depth - 1, self.frames[new_depth - 2].call_seq);
        } else {
            self.trace.region_policy.clearCallerContext();
        }
    }

    /// Lay out a host-entered closure's window at `stack_top`, bind `args`
    /// exactly like the `.call` arm, and push its frame; returns the callee
    /// base. Shared by `callValue`'s closure arm and the doc 60 H1 host-call
    /// entry (`pushHostCall`). Fails, with nothing mutated, on the depth limit
    /// or register capacity (`StackOverflow`).
    /// Straight-line and allocation-free through the push (which raises
    /// `stack_top`): no safepoint may intervene, so the args written above
    /// `stack_top` are never seen unrooted by the collector.
    inline fn bindAndPushClosure(self: *Vm, cl: *const Closure, args: []const Value) Error!usize {
        const cp = cl.proto;
        if (self.depth >= self.depthLimit()) return Error.StackOverflow;
        if (!cp.is_vararg or args.len <= cp.num_params) {
            // No surplus varargs ⇒ the separate arg region below the
            // window is redundant: bind params straight into the callee
            // window (one copy, not two — this is the common boundary
            // crossing, and the double copy was ~30 instructions/call
            // in the embedding callgrind profile). Surplus args to a
            // non-vararg callee are simply dropped, exactly what the
            // two-region layout did by never reading them.
            const cb = self.stack_top;
            const nreg: usize = cp.num_registers;
            if (cb + nreg > self.regCapacity()) return Error.StackOverflow;
            const np = @min(cp.num_params, args.len);
            // The window, lane bases and register count are taken once:
            // through `self`/`cp` every lane store may alias them, so LLVM
            // reloaded both bases and `num_registers` on every iteration
            // (doc 60 §5.6).
            const w = self.frameWindow(cb, nreg);
            for (args[0..np], 0..) |v, i| w.set(i, v);
            var i: usize = np;
            while (i < nreg) : (i += 1) w.setNil(i);
            self.pushFrameTrusted(cl, cp.num_registers, cb, 0, 0, 0, 0);
            return cb;
        }
        // Surplus varargs: args land in a region at `arg_base`; the callee
        // window sits directly above. The surplus stays in the arg region
        // (below the callee base), stable and — once the push raises
        // `stack_top` — GC-rooted, exactly as the `.call` arm leaves them in
        // the caller's window. Reserves `args.len + num_registers` slots.
        const arg_base = self.stack_top;
        const cb = arg_base + args.len;
        if (cb + cp.num_registers > self.regCapacity()) return Error.StackOverflow;
        for (args, 0..) |v, i| self.regSet(arg_base + i, v);
        var i: usize = 0;
        while (i < cp.num_registers) : (i += 1) {
            self.regSet(cb + i, if (i < cp.num_params)
                self.regGet(arg_base + i)
            else
                Value.nil());
        }
        const va_count: usize = args.len - cp.num_params;
        const va_base: usize = arg_base + cp.num_params;
        self.pushFrameTrusted(cl, cp.num_registers, cb, 0, 0, va_base, va_count);
        return cb;
    }

    /// Doc 60 H1: the push half of a host call into a closure — everything
    /// `callValue` does before it runs the frame, minus the generic callee
    /// dispatch and the reentry increment (which `runPushedFrame` owns).
    /// Same checks in the same order as `callValue` (the `final_cut` clear,
    /// then the reentry limit, then depth and capacity), so a rejection leaves
    /// the VM exactly as `callValue` would. Returns the callee base.
    /// `inline`: an out-of-line `Error!usize` comes back through memory as a
    /// 2-byte error store plus an 8-byte payload store that the caller reads
    /// as one 16-byte load — a store-forwarding stall on every call
    /// (measured, doc 60 H1).
    pub inline fn pushHostCall(self: *Vm, cl: *const Closure, args: []const Value) Error!usize {
        std.debug.assert(!self.reg_top_pending);
        if (self.final_cut != null) self.retireFinalCut(); // doc 21: host reentry reuses the stack
        if (self.native_reentry_depth >= max_native_reentry) return Error.StackOverflow;
        return self.bindAndPushClosure(cl, args);
    }

    /// Doc 60 §4.1: run the frame a host entry just pushed at
    /// `frames[entry_depth]` (callee window at `base`) to its boundary return.
    /// VM-owned, no C-API dependency: H1 calls it after `pushHostCall`, and
    /// the H3 `.S` entry reaches it through `capi.mahina_hostcall_chain` after
    /// its own push. It owns `native_reentry_depth` on both edges (the same
    /// `defer` `callValue` uses), so callbacks during the run see the raised
    /// count and the decrement lands before the caller's fault handling or
    /// result parking. Dispatch is `execWithEntry`'s: `.fast` iff
    /// `runFastPath()`, else `.full` through `execWith`, with its errdefers
    /// (`abortRaised`, then `clearPendingExitAnchor`). On an error the frames
    /// stay live for the caller's `describeFault`, as in `callValue`.
    /// On success `depth == entry_depth` and `stack_top` is still raised over
    /// the popped window, so the `FrameResult` registers are readable; the
    /// caller copies them out and restores `stack_top`.
    /// `inline` for the same reason as `pushHostCall`: its callers (H1's
    /// `callClosure`, H3's chain function) each want it flattened, not an
    /// extra frame passing an error union through memory.
    pub inline fn runPushedFrame(self: *Vm, entry_depth: u32, base: usize) Error!FrameResult {
        std.debug.assert(self.depth == entry_depth + 1);
        // Doc 61 §4.2: a host entry needs no marking of its own. At depth > 0
        // it runs inside a host fn, whose caller frame the dispatch native
        // arm or `callValue` already marked in flight.
        std.debug.assert(entry_depth == 0 or self.frames[entry_depth - 1].in_flight);
        self.native_reentry_depth += 1;
        defer self.native_reentry_depth -= 1;
        if (self.final_cut != null) self.retireFinalCut();
        const cl = self.frames[entry_depth].closure;
        return switch (try self.execWithEntry(cl, cl.proto, base, entry_depth + 1)) {
            .finished => |fr| fr,
            // `native_reentry_depth` is raised above, so a due suspend is
            // deferred past this run (doc 68 §8): exec never suspends here.
            .suspended => unreachable,
        };
    }

    /// Doc 86 §9.6: `runPushedFrame` for an outermost entry a debug session
    /// records, which `entry` describes: a keyframe can be taken inside it
    /// while it runs. The VM was idle when the host pushed the frame. As in
    /// `runPushedFrame`, an error leaves the frames for the caller's fault
    /// handling, and success leaves `stack_top` over the results.
    pub fn runHostEntry(self: *Vm, entry: HostEntry) Error!FrameResult {
        std.debug.assert(self.depth == 1 and self.native_reentry_depth == 0 and self.host_entry == null and self.current == null);
        std.debug.assert(self.frames[0].base == entry.base);
        self.host_entry = entry;
        defer self.host_entry = null;
        return self.runPushedFrame(0, entry.base);
    }

    /// Doc 86 §9.6: run a VM restored from a keyframe taken inside a host
    /// entry (`host_entry`) to the entry's boundary, as the live entry ran
    /// it: under the entry's reentry, which the restore counted, and the
    /// bounded dispatch of the main stack. Never through `exec`, whose task
    /// drain the live entry did not run, and whose closing of an uncaught
    /// error is the entry's own to do (`escapeHostEntry`).
    /// Returns what `runHostEntry` did; the entry is left either way, as
    /// the live one is.
    pub fn resumeHostEntry(self: *Vm) Error!FrameResult {
        std.debug.assert(self.host_entry != null and self.native_reentry_depth == 1);
        defer {
            self.host_entry = null;
            self.native_reentry_depth = 0;
        }
        if (self.final_cut != null) self.retireFinalCut();
        // Doc 63 §5.6: as `execWithEntry` moves it for the live entry.
        self.heap.bumpHostEpoch();
        return switch (try self.execWith(1, null)) {
            .finished => |fr| fr,
            // The raised reentry defers a due suspend (doc 68 §8).
            .suspended => unreachable,
        };
    }

    /// Call a mahina callable from native (host) code, run it to completion, write up
    /// to `results_out.len` results into `results_out`, and return the count
    /// actually written. `callee` must be a closure or native `Value` (else
    /// `TypeError`). This is the keystone reentrancy primitive: a native that holds
    /// `*Vm` via its ctx (`pcall`/`xpcall`, the `table.sort` comparator, `gsub`
    /// function-replacement) drives a mahina function and gets its results back.
    ///
    /// It runs a **depth-bounded** nested dispatch (`execWith(entry_depth + 1)`)
    /// that returns the instant the nested top frame returns. It mutates only
    /// `self.{frames[entry_depth..], depth, stack_top, native_reentry_depth}` — the
    /// outer dispatch loop's hot locals (`frame/base/regs/pc`) live on the Zig
    /// stack of the *outer* `execImpl` and are never touched. On **success** it
    /// restores `stack_top` to the entry value (`depth` is already back via the
    /// bounded `ret`). On **error** it deliberately does NOT unwind — frames are
    /// left live so the catcher (`pcall`) can read them via `describeFault` before
    /// it restores `depth`/`stack_top`. This matches the whole-VM invariant that a
    /// runtime error leaves `self.frames` intact for fault description.
    ///
    /// Precondition (asserted): no multret pair is pending (`!reg_top_pending`).
    /// An armed suspend is fine: the raised `native_reentry_depth` defers it
    /// past the nested run (doc 68 §8), because a suspend taken across this
    /// Zig frame would have no resume cursor. Doc 68's continuation frames
    /// retire this function for the VM's own natives and metamethods.
    ///
    /// GC contract for callers: `results_out` heap values are rooted only while the
    /// caller's own register window / scratch holds them; consume them before the
    /// next allocation without stashing a raw `Value` across a safepoint.
    /// Embedding (doc 59 §3.5): invoke an embedder-registered host function —
    /// the SINGLE funnel for every host-native invocation (the dispatch `.call`
    /// native arm and `callValue`'s `.native` arm both route here, so a future
    /// effect-recording chunk cannot miss a path). The binding owns its own
    /// result protocol (`host != null ⇒ effect/multi/recorded all null`).
    ///
    /// The host never writes its caller's destination. Host callbacks are
    /// arbitrary embedder code, so the NativeMultiFn read-args-first
    /// discipline can't be imposed on them, and the destination may alias
    /// `args` (`pcall`'s results sit one slot below its args, a `__call`
    /// redirect's at the same slot). It may also reach past `stack_top`,
    /// where a nested `mh_call` from the host lays out its frames. So the host
    /// writes a private range of `host_out` (at most `max_host_results` of the
    /// `want` asked for), and the returned slice of it holds the results. The
    /// range is free again once this returns: the caller copies the slice out
    /// before anything else can run a host fn. Inline, because both callers
    /// are on the host-call path and a call here costs more than the work.
    /// Doc 63 §5.8: the thunk `irinterp.HostCall` carries. The executor passes
    /// the entered trace record, so the shim can suspend against it.
    fn hostCallThunk(ctx: *anyopaque, record: *anyopaque, site: u32, regs: RegWindow) u32 {
        const self: *Vm = @ptrCast(@alignCast(ctx));
        const ct: *trace.Trace = @ptrCast(@alignCast(record));
        return @backingInt(self.traceHostCall(ct, site, regs));
    }

    /// Doc 63 §5.8: the C-ABI shim a native `call_host` calls
    /// (`NativeSeedCtx.host_call_fn`). The page bakes the ctx, whose `vm` is
    /// valid for the episode, and the site index; the trace is the
    /// dispatcher's published `executing` borrow (a precise page never links
    /// or fuses, so the code reaching here is always that trace's).
    fn nativeHostCallFn(ctx: *const trace.NativeSeedCtx, site_ix: u32) callconv(.c) u32 {
        const self: *Vm = @ptrCast(@alignCast(ctx.vm));
        const ct = self.trace.executing.?;
        self.trace.native_host_calls +%= 1;
        const site = ct.code.host_sites[site_ix];
        const frame = &self.frames[self.depth - 1];
        const regs = self.frameWindow(frame.base, @as(usize, site.a) + @max(@as(usize, site.nargs) + 1, site.nwanted));
        return @backingInt(self.traceHostCall(ct, site_ix, regs));
    }

    /// Doc 63 §5.8: the shim a traced `call_host` runs. Mirrors tier-0's host
    /// arm: the frame is left as tier-0 has it at a call in progress (§5.5, so a
    /// collection masks it at B and an error locates at B), the callback runs
    /// with the JIT suspended (§5.9), and the results land in the window for the
    /// coherent `host_result` reads. The trace's own entry lease stays held, so
    /// a retirement inside the callback only defers.
    pub fn traceHostCall(self: *Vm, ct: *trace.Trace, site_ix: u32, regs: RegWindow) table_runtime.Status {
        const site = ct.code.host_sites[site_ix];
        const frame = &self.frames[self.depth - 1];
        frame.pc = site.b_pc;
        frame.in_flight = true;
        const ts = &self.trace;
        std.debug.assert(ts.suspended_trace == null);
        ts.suspended_trace = ct;
        ts.raiseSuspend();
        defer {
            ts.lowerSuspend();
            ts.suspended_trace = null;
        }
        const nat = function.Native.fromHeader(regs.get(site.a).asHeap());
        const args = self.gatherScratch(frame.base + site.a + 1, frame.base + site.a + 1 + site.nargs);
        const res = self.callHostNative(nat, args, site.nwanted, true) catch |e| return self.hostStatus(e);
        // A failure above leaves `in_flight` set and `pc` at B, as tier-0 does.
        var k: usize = 0;
        while (k < res.len) : (k += 1) regs.set(site.a + k, res[k]);
        while (k < site.nwanted) : (k += 1) regs.set(site.a + k, Value.nil());
        frame.pc = site.b_pc + 1;
        frame.in_flight = false;
        return .ok;
    }

    /// Doc 63 §5.9: the exit at `exit_instr` is a `guard_native` whose native
    /// has reached the disturb threshold.
    fn nativeBlacklisted(t: *const trace.Trace, exit_instr: u32) bool {
        const ins = t.code.instrs[exit_instr];
        if (ins.op != .guard_native) return false;
        const k = t.code.consts[@intCast(ins.aux)];
        return function.Native.fromHeader(k.asHeap()).disturbs >= function.disturb_threshold;
    }

    /// Doc 63 §5.8: the status a failed host call raises. The catchable
    /// failures are exactly these three (`capi.zig` stages nothing else); an
    /// error nothing may catch, which an entry nested in the call ended
    /// with, is kept for `raisedError`.
    fn hostStatus(self: *Vm, e: Error) table_runtime.Status {
        return switch (e) {
            error.OutOfMemory => .out_of_memory,
            error.TypeError => .type_error,
            error.LuaError => .lua_error,
            error.StackOverflow => .stack_overflow,
            else => {
                std.debug.assert(!catchable(e));
                self.trace.host_error = e;
                return .uncatchable;
            },
        };
    }

    /// The error a trace's failed operation raises (`ExecResult.runtime_error`).
    fn raisedError(self: *const Vm, runtime_error: u32) Error {
        const status: table_runtime.Status = @fromBackingInt(@intCast(runtime_error));
        if (status != .uncatchable) return table_runtime.toError(status);
        return narrowError(self.trace.host_error);
    }

    /// `traced` (a traced call's shim, doc 63 §5.8) drops the recording
    /// branch: no recording is active while a trace runs.
    inline fn callHostNative(self: *Vm, nat: *function.Native, args: []const Value, want: usize, comptime traced: bool) Error![]const Value {
        const hb = nat.host.?;
        std.debug.assert(nat.effect == null and nat.multi == null and nat.recorded == null);
        if (self.host_out.len == 0) self.host_out = try self.gpa.alloc(Value, host_out_slots);
        const n = @min(want, max_host_results);
        const lo = self.host_out_top;
        if (lo + n > self.host_out.len) return Error.StackOverflow;
        self.host_out_top = lo + n;
        // Error or not, the host has returned and its range is free again.
        defer self.host_out_top = lo;
        const buf = self.host_out[lo .. lo + n];
        // Doc 63 §5.9: a call made while a recording is active runs its
        // callbacks suspended, so they cannot feed that recording. (A traced
        // call's shim has raised it already, and no recording is active then.)
        // Out of line, so the common call keeps no flag live across the host:
        // inline, the pair cost 20 instructions per pure call (§5.10.5).
        if (traced) {
            std.debug.assert(!self.trace.isRecording());
        } else {
            // Doc 86 §9.6: under a debug session a call a replay cannot
            // repeat is a barrier, and a pure call's results are checked.
            // (A session holds the JIT suspended, so a traced call never
            // meets one.)
            if (self.debug != null) return self.callHostDebugged(nat, args, buf);
            if (self.trace.isRecording()) return self.callHostRecording(nat, args, buf);
        }
        // Doc 63 §5.9: a call during which the epoch moved disturbs. Counted
        // in a `defer` so a failing call counts the same as a successful one.
        const epoch = self.heap.host_epoch;
        defer if (self.heap.host_epoch != epoch) {
            nat.disturbs +|= 1;
        };
        const produced = hb.call(hb.ctx, @ptrCast(self), args, buf) catch |e| return narrowError(e);
        return buf[0..@min(produced, n)];
    }

    /// `callHostNative`'s call under a debug session (doc 86 §9.6). Of a
    /// host function a replay cannot repeat, the session is told first, and
    /// if it lets the call run, the call runs with the effect log off, as
    /// an unrecordable native does (`beginBarrier`). A pure function's
    /// results go to the session, which checks a replay's against the live
    /// run's.
    noinline fn callHostDebugged(self: *Vm, nat: *function.Native, args: []const Value, buf: []Value) Error![]const Value {
        const hb = nat.host.?;
        const d = self.debug.?;
        const replayable = hb.kind == .pure or (hb.kind == .effect and self.host_flags.logged);
        const unrecorded = if (replayable) false else if (d.host_barrier) |f| try f(d.ctx, self, hb) else false;
        const mode = self.effect_mode;
        if (unrecorded) self.effect_mode = .off;
        defer self.effect_mode = mode;
        const epoch = self.heap.host_epoch;
        defer if (self.heap.host_epoch != epoch) {
            nat.disturbs +|= 1;
        };
        const produced = hb.call(hb.ctx, @ptrCast(self), args, buf) catch |e| return narrowError(e);
        const results = buf[0..@min(produced, buf.len)];
        if (hb.kind == .pure) if (d.host_returned) |f| try f(d.ctx, self, hb, results);
        return results;
    }

    /// `callHostNative`'s call while a recording is active: the same call and
    /// disturbance count, with the JIT suspended around it (§5.9). `buf` is
    /// the caller's private `host_out` range.
    noinline fn callHostRecording(self: *Vm, nat: *function.Native, args: []const Value, buf: []Value) Error![]const Value {
        const hb = nat.host.?;
        const epoch = self.heap.host_epoch;
        defer if (self.heap.host_epoch != epoch) {
            nat.disturbs +|= 1;
        };
        self.trace.raiseSuspend();
        defer self.trace.lowerSuspend();
        const produced = hb.call(hb.ctx, @ptrCast(self), args, buf) catch |e| return narrowError(e);
        return buf[0..@min(produced, buf.len)];
    }

    /// `callValue`'s native dispatch once `args` are rooted (the caller parked
    /// them). Results go straight into `results_out` (a concrete count is always
    /// wanted here; the `all_results` stamping path is dispatch-only).
    fn callNativeUnparked(self: *Vm, nat: *function.Native, args: []const Value, results_out: []Value) Error!usize {
        if (nat.host != null) {
            // Embedder host fn (doc 59 §3.5): the single invocation
            // funnel. `results_out` may alias `args` (`pcall` passes slices
            // of its own args and out); the funnel's private buffer makes
            // that safe.
            const res = try self.callHostNative(nat, args, results_out.len, false);
            // Whole-word stores: `results_out` is often a host buffer the C
            // side reads as 8-byte words (`Value.storeWords`).
            for (res, 0..) |v, k| Value.storeWords(&results_out[k], v);
            return res.len;
        }
        const saved_native = self.unparked_native;
        const saved_depth = self.unparked_depth;
        self.unparked_native = nat;
        self.unparked_depth = self.depth;
        defer {
            self.unparked_native = saved_native;
            self.unparked_depth = saved_depth;
        }
        if (nat.effect) |kind| {
            const r = try performEffect(self, kind, nat, args);
            if (results_out.len == 0) return 0;
            results_out[0] = r;
            return 1;
        } else if (nat.multi != null and results_out.len >= 2) {
            // `out` does not overlap `args`: for a direct call they are the
            // caller's two distinct buffers; for a `__call` redirect `args`
            // is the parked window at/above `pbase` while `results_out` is
            // the original caller's buffer below it. Either way a
            // strictly-safer case of the NativeMultiFn alias contract.
            const produced = nat.multi.?(@ptrCast(self), args, results_out) catch |e| return self.nativeUnparkedFailed(e, args, results_out);
            return @min(produced, results_out.len);
        } else {
            const r = nat.func(@ptrCast(self), args) catch |e| return self.nativeUnparkedFailed(e, args, results_out);
            if (results_out.len == 0) return 0;
            results_out[0] = r;
            return 1;
        }
    }

    /// Root `v`, a value a native holds only in a Zig local, across the
    /// re-entrant `callValue`s it is about to make: park it at `stack_top`
    /// and raise `stack_top` over it, as `callValue` parks a native callee's
    /// arguments (`fillKeep` keeps the gaps between windows whole). Pass
    /// the returned slot to `unparkTemp`. An error between the two leaves
    /// `stack_top` raised for the catcher, which restores it.
    pub fn parkTemp(self: *Vm, v: Value) Error!usize {
        const slot = self.stack_top;
        if (slot + 1 > self.regCapacity()) return Error.StackOverflow;
        self.regSet(slot, v);
        self.stack_top = slot + 1;
        return slot;
    }

    /// Read back the value `parkTemp` rooted at `slot` and lower `stack_top`
    /// to it.
    pub fn unparkTemp(self: *Vm, slot: usize) Value {
        std.debug.assert(self.stack_top == slot + 1);
        self.stack_top = slot;
        return self.regGet(slot);
    }

    pub fn callValue(self: *Vm, callee: Value, args: []const Value, results_out: []Value) Error!usize {
        if (!callee.isHeap()) return Error.TypeError;
        std.debug.assert(!self.reg_top_pending);
        if (self.final_cut != null) self.retireFinalCut(); // doc 21: host reentry reuses the stack
        if (self.native_reentry_depth >= max_native_reentry) return Error.StackOverflow;
        if (self.host_flags.guest_calls_refused) return Error.GuestCallRefused;
        self.native_reentry_depth += 1;
        defer self.native_reentry_depth -= 1;
        // Doc 63 §5.6: re-entry, including metamethod dispatch (`indexGet`'s
        // `__index`), can change anything a trace relies on. A closure
        // callee bumps again in `execWithEntry`; a native callee only here.
        self.pkg_map_locked = true;
        self.heap.bumpHostEpoch();

        // Doc 61 §4.2: the current frame is in flight inside its instruction
        // while the re-entered code runs (a metamethod, a native's callback,
        // a host `mh_call`), whether that pushes a frame above it or runs a
        // native that might. Restored on success only: an error leaves it set
        // with the retained faulting frames, for the catcher. For an `xpcall`
        // handler the current frame is the topmost faulting one, so this is
        // also §4.4's mark.
        if (self.depth == 0) return self.callValueIn(callee, args, results_out);
        const fr = &self.frames[self.depth - 1];
        const prev_in_flight = fr.in_flight;
        fr.in_flight = true;
        const n = try self.callValueIn(callee, args, results_out);
        fr.in_flight = prev_in_flight;
        return n;
    }

    /// `callValue`'s dispatch on the callee kind, once the re-entry is
    /// counted and the current frame marked in flight.
    inline fn callValueIn(self: *Vm, callee: Value, args: []const Value, results_out: []Value) Error!usize {
        switch (callee.heapType()) {
            // Native callee: no frame — mirror the `.call` `.native` dispatch arm.
            // Results go straight into `results_out` (a concrete count is always
            // wanted here; the `all_results` stamping path is dispatch-only).
            .native => {
                const nat = function.Native.fromHeader(callee.asHeap());
                // Doc 61 P3: a native callee gets `args` straight from the
                // caller, often Zig locals (the fused `a[i][j]` intermediate,
                // gsub captures, a synthesized error value, a searcher's loader
                // data) that nothing roots. A native that re-enters the VM
                // (`table.sort`'s comparator, `print`'s `__tostring`, a host
                // fn calling `mh_collect`) could then have them swept while it
                // still holds them. The callee itself is no better off: a
                // metamethod native whose callback drops the last reference to
                // it (and collects) would be freed while it runs, along with a
                // host fn's ctx. Park the callee and a copy of `args` at
                // `stack_top`, the shape of a Lua call's function slot plus its
                // arguments, and raise `stack_top` over them, so they stay
                // rooted for the call and every re-entry lays its window (and
                // scratch) above them. The native still reads the caller's
                // `args`, so the alias relationships between `args` and
                // `results_out` are unchanged. Restored on success; an error
                // leaves it raised for the catcher (as the `__call` arm).
                const pbase = self.stack_top;
                if (pbase + 1 + args.len > self.regCapacity()) return Error.StackOverflow;
                self.regSet(pbase, callee);
                for (args, 0..) |v, i| self.regSet(pbase + 1 + i, v);
                self.stack_top = pbase + 1 + args.len;
                const n = try self.callNativeUnparked(nat, args, results_out);
                self.stack_top = pbase;
                return n;
            },
            // Closure callee: lay out a fresh window at `stack_top`, bind params
            // exactly like the `.call` arm, push, and run a bounded nested exec.
            .function => {
                const cl = Closure.fromHeader(callee.asHeap());
                const cp = cl.proto;
                const entry_depth = self.depth;
                const saved_top = self.stack_top;
                const callee_base = try self.bindAndPushClosure(cl, args);

                // No `errdefer` restore: a runtime error must leave `self.frames`
                // live (depth raised) so the catching `pcall` can synthesize the
                // located message before it restores the boundary — the whole-VM
                // "errors don't unwind frames" invariant. Success falls through to
                // the explicit `stack_top` restore below.
                const outcome = try self.execWithEntry(cl, cp, callee_base, entry_depth + 1);
                const res = switch (outcome) {
                    .finished => |f| f,
                    // `callValue` raised `native_reentry_depth`, so a due
                    // suspend is deferred past this run (doc 68 §8).
                    .suspended => unreachable,
                };
                // The boundary frame is popped (`depth == entry_depth`) but
                // `stack_top` is still raised over its window, so its result
                // registers are live and rooted. Copy them out before shrinking.
                const src = callee_base + res.reg;
                const n = @min(@as(usize, res.count), results_out.len);
                var k: usize = 0;
                // Whole-word stores: `results_out` is often a host buffer the
                // C side reads as 8-byte words (`Value.storeWords`).
                while (k < n) : (k += 1) Value.storeWords(&results_out[k], self.regGet(src + k));
                self.stack_top = saved_top;
                return n;
            },
            // `__call` from a host reentry (`pcall`/`xpcall`/`table.sort`
            // comparator/`gsub` fn): a non-callable heap value with a `__call`
            // metamethod is invoked as `handler(value, args...)`, identically to
            // the bytecode `.call` arm — both redirect through `callValue`, so a
            // callable table is callable from *every* site, not just bytecode.
            // We park `[callee, args...]` contiguously at `stack_top` and raise
            // `stack_top` over it so the collector roots the redirect args, then
            // recurse. The recursion chains a deeper `__call` naturally, bounded
            // by `native_reentry_depth` (a `__call` cycle surfaces as a catchable
            // StackOverflow, never a hang). On success we shrink back; on error
            // we leave `stack_top` raised — the catcher (`protectedCall`) restores
            // its own captured boundary, which subsumes this region, and reads the
            // still-live faulting frames for `describeFault` first.
            else => {
                const handler = self.metamethod(callee, self.mm.call);
                if (handler.isNil()) return Error.TypeError;
                const need = 1 + args.len;
                const pbase = self.stack_top;
                if (pbase + need > self.regCapacity()) return Error.StackOverflow;
                self.regSet(pbase, callee);
                for (args, 0..) |v, i| self.regSet(pbase + 1 + i, v);
                self.stack_top = pbase + need; // root the parked redirect args
                const n = try self.callValue(handler, self.gatherScratch(pbase, pbase + need), results_out);
                self.stack_top = pbase; // success only (see note above)
                return n;
            },
        }
    }

    /// `callNativeUnparked`'s error edge. `pcall`/`xpcall` of a Lua
    /// function ask for a protected frame (doc 68 §5), which only an
    /// instruction can give; under `callValue` there is a Zig frame anyway,
    /// so the call is protected in Zig.
    inline fn nativeUnparkedFailed(self: *Vm, e: anyerror, args: []const Value, results_out: []Value) Error!usize {
        return switch (entrySignal(e) orelse return narrowError(e)) {
            .pcall => self.protectedCallSync(.pcall, args, results_out),
            .xpcall => self.protectedCallSync(.xpcall, args, results_out),
            .co_resume => self.resumeSync(args, results_out),
            .co_wrap => self.wrapSync(args, results_out),
            // `yield` signals only where it can yield, and nothing called
            // from Zig can (`native_reentry_depth` is raised).
            .co_yield => unreachable,
            .native_act => self.activationSync(args, results_out),
        };
    }

    /// Doc 68 §5.1: a resumable native called from Zig that needs a Lua
    /// call finishes here, from the state it left (`act_seed`), making its
    /// calls through `callValue`. Returns the count of results it wrote.
    fn activationSync(self: *Vm, args: []const Value, results_out: []Value) Error!usize {
        const seed = self.takeActSeed();
        switch (seed.kind) {
            .sort => {
                try stdtable.sortSync(self, seed, args);
                return 0;
            },
            .gsub => return stdstring.gsubSync(self, seed, args, results_out),
            .dofile => return stdload.dofileSync(self, seed, results_out),
            .require => return stdpackage.requireSync(self, seed, args, results_out),
            .tostring => return tostringSync(self, seed, args, results_out),
            .print => return printSync(self, seed, args),
        }
    }

    /// A resumable native step whose activation call takes a dynamic number
    /// of arguments (`native_act.dynamicArgs`) says where they end, register
    /// `end` of its frame: the span is a multret producer's, which the
    /// activation's call consumes at once.
    pub fn setActArgsEnd(self: *Vm, end: usize) void {
        self.setPendingTop(self.frames[self.depth - 1].base + end);
    }

    /// The state the resumable native that just signalled left.
    pub fn takeActSeed(self: *Vm) native_act.Seed {
        const seed = self.act_seed.?;
        self.act_seed = null;
        return seed;
    }

    // ---- doc 76 §6: to-be-closed variables ----

    /// The rest of a `close` (`from` its operand) or `ret_close` (`from` 0)
    /// at instruction `pc` of the top frame, once the `__close` of the
    /// variable in register `below` raised `err`: the variables still open
    /// under it are closed with the error, in Zig (an error's closes are
    /// never yieldable, as in Lua), and the error is returned to raise.
    fn closeRaised(self: *Vm, pc: usize, from: u16, below: u16, err: Value) Error {
        const slot = self.parkTemp(err) catch |e| return e;
        _ = self.closeFrameVars(self.depth - 1, pc, from, below, false, slot) catch |e| return e;
        self.pending_error = self.unparkTemp(slot);
        return Error.LuaError;
    }

    /// Close the to-be-closed variables of frame `fi`, at instruction `fpc`,
    /// in registers `>= from`, highest first: `__close(v, err)` for each one
    /// that is not nil or false. `unwinding`: for an error unwinding through
    /// the frame, so the ones `TbcVar.isLiveAt` `fpc` with close cursor
    /// `cursor` (`closeCursor`); else for the rest of the `close` or
    /// `ret_close` at `fpc`, so the ones `openAt` it below register
    /// `cursor`. `err` is the value in stack slot `err_slot`, rooted by the
    /// caller; an error a `__close` raises replaces it there, for the rest.
    /// Returns whether one did.
    fn closeFrameVars(self: *Vm, fi: u32, fpc: usize, from: u16, cursor: ?u16, unwinding: bool, err_slot: usize) Error!bool {
        const proto = self.frames[fi].closure.proto;
        const base = self.frames[fi].base;
        var raised = false;
        var i = proto.tbc_vars.len;
        while (i > 0) {
            i -= 1;
            const tv = proto.tbc_vars[i];
            if (tv.reg < from) continue;
            if (!(if (unwinding) tv.isLiveAt(proto.code, fpc, cursor) else tv.openAt(fpc) and tv.reg < cursor.?)) continue;
            const v = self.regGet(base + tv.reg);
            if (!v.isTruthy()) continue;
            if (try self.callClose(v, self.regGet(err_slot))) |e| {
                self.regSet(err_slot, e);
                raised = true;
            }
        }
        return raised;
    }

    /// Call `v`'s `__close(v, err)`, protected: an error it raises is
    /// returned as a value once its frames, their own to-be-closed variables
    /// closed first, are discarded, as `pcall`'s would be. An error nothing
    /// may catch propagates.
    fn callClose(self: *Vm, v: Value, err: Value) Error!?Value {
        const handler = self.metamethod(v, self.mm.close);
        // The metamethod can be gone since the `tbc` checked for it.
        if (!self.isCallable(handler)) {
            var msg_buf: [64]u8 = undefined;
            return try self.heap.internValue(std.fmt.bufPrint(&msg_buf, "attempt to call a {s} value (metamethod 'close')", .{handler.typeName()}) catch unreachable);
        }
        const entry_depth = self.depth;
        const entry_top = self.stack_top;
        const entry_in_flight = entry_depth > 0 and self.frames[entry_depth - 1].in_flight;
        const raises_before = if (self.debug) |d| d.raises else 0;
        _ = self.callValue(handler, &.{ v, err }, &.{}) catch |e| {
            if (!catchable(e)) return e;
            // Doc 86 §5.4: a native `__close`'s own error.
            if (self.debug) |d| d.onNativeRaise(self, handler, raises_before, e, null);
            const errval = self.pending_error orelse try self.synthErrorValue(e);
            self.pending_error = null;
            self.reg_top_pending = false;
            const final = (try self.closeUnwound(entry_depth, errval, &.{}, true)) orelse errval;
            self.unwindTo(entry_depth, entry_top);
            if (entry_depth > 0) self.frames[entry_depth - 1].in_flight = entry_in_flight;
            return final;
        };
        return null;
    }

    /// Saved `depth_limit` and `reg_limit` bracketed by `enterErrorLimits` /
    /// `restore` during error `__close` unwinding and `xpcall` error handlers.
    const ErrorLimits = struct {
        prev_depth_limit: u32,
        prev_reg_limit: usize,

        fn restore(self: ErrorLimits, vm: *Vm) void {
            vm.depth_limit = self.prev_depth_limit;
            vm.reg_limit = self.prev_reg_limit;
        }
    };

    /// Doc 76 §6.5 (D9/D10): grant depth and register slack on the current
    /// stack for error `__close` handlers and `xpcall` message handlers,
    /// restored on every exit edge via `defer limits.restore(self)`. Caps at
    /// `error_reg_limit` (`total_stack_slots - 1`) so every frame leaves at
    /// least one slot inside `total_stack_slots` for `closeUnwound`'s error.
    fn enterErrorLimits(self: *Vm) ErrorLimits {
        const prev: ErrorLimits = .{
            .prev_depth_limit = self.depth_limit,
            .prev_reg_limit = self.reg_limit,
        };
        self.depth_limit = max_error_call_depth;
        self.reg_limit = error_reg_limit;
        return prev;
    }

    /// Doc 76 §6.3: before a catcher discards frames `[lo, depth)`, close
    /// their to-be-closed variables, top frame first, passing `err`. `keep`
    /// are values the catcher holds off the stack (an `xpcall` handler's
    /// results): rooted meanwhile, and put back after, since the closes'
    /// calls may use the scratch they sit in. `at_fault`: the top frame is
    /// at the instruction that raised (an error unwinding), not suspended
    /// past a call (`coroutine.close`). Returns the error a `__close` raised
    /// last, or null if none did.
    fn closeUnwound(self: *Vm, lo: u32, err: Value, keep: []Value, at_fault: bool) Error!?Value {
        const orig_top = self.depth;
        if (!holdsTbc(self.frames[lo..orig_top])) return null;
        const err_limits = self.enterErrorLimits();
        defer err_limits.restore(self);
        var raised = false;
        var has_slot = false;
        var prev_slot: usize = 0;
        var keep_len = keep.len;
        var i = orig_top;
        while (i > lo) {
            i -= 1;
            const proto = self.frames[i].closure.proto;
            if (proto.tbc_vars.len == 0) continue;
            const fpc: usize = if ((at_fault and i == orig_top - 1) or self.frames[i].in_flight)
                self.frames[i].pc
            else
                self.frames[i].pc -| 1;
            const cursor = self.closeCursor(i, self.depth);
            const slot = self.frames[i].base + proto.num_registers;
            std.debug.assert(slot + 1 <= self.tags.len);
            // Close open upvalues above `slot` before seating `err`/`keep` there.
            self.closeUpvaluesFrom(slot);
            self.dropRegionActivationsFromDepth(i + 1);
            var overflowed_keep = false;
            if (slot + 1 + keep_len > self.tags.len) {
                // `keep` pushes past `total_stack_slots`: drop `keep` and turn
                // the stack overflow into the current error, leaving `slot + 1`
                // inside `tags.len` so this frame's `<close>` and lower ones still run.
                keep_len = 0;
                raised = true;
                overflowed_keep = true;
            }
            if (!has_slot) {
                if (!overflowed_keep) {
                    self.regSet(slot, err);
                    for (keep[0..keep_len], 0..) |v, k| self.regSet(slot + 1 + k, v);
                } else {
                    self.regSet(slot, Value.nil());
                }
                has_slot = true;
            } else {
                std.debug.assert(slot <= prev_slot);
                if (!overflowed_keep) {
                    for (0..1 + keep_len) |k| self.regSet(slot + k, self.regGet(prev_slot + k));
                } else {
                    self.regSet(slot, Value.nil());
                }
            }
            prev_slot = slot;
            self.depth = i + 1;
            self.stack_top = slot + 1 + keep_len;
            self.frames[i].pc = fpc;
            self.frames[i].in_flight = true;
            if (overflowed_keep) {
                // Synthesize after rewinding depth/pc so the overflow is
                // attributed to frame `i` like a `callClose` overflow.
                self.regSet(slot, try self.synthErrorValue(Error.StackOverflow));
            }
            if (try self.closeFrameVars(i, fpc, 0, cursor, true, slot)) raised = true;
        }
        if (!has_slot) return null;
        for (keep[0..keep_len], 0..) |*v, k| v.* = self.regGet(prev_slot + 1 + k);
        const ret: ?Value = if (raised) self.regGet(prev_slot) else null;
        self.stack_top = prev_slot;
        return ret;
    }

    /// Doc 68 P2: the close cursor of frame `fi` (of `top` frames) when it
    /// is in flight at a `close`/`ret_close` whose `__close` runs in the
    /// frame above (`closeStep`): the variables from that register up are
    /// closed or closing. Null for any other frame.
    fn closeCursor(self: *const Vm, fi: u32, top: u32) ?u16 {
        if (!self.frames[fi].in_flight or fi + 1 >= top) return null;
        const above = &self.frames[fi + 1];
        if (above.ctl.cont != .finish_op) return null;
        return switch (self.frames[fi].closure.proto.code[self.frames[fi].pc].op) {
            .close, .ret_close => above.ret_dest,
            else => null,
        };
    }

    /// `pcall(f, ...)`/`xpcall(f, h, ...)` (`args` as the natives get them)
    /// protected in Zig: `f` runs through `callValue`, so nothing it runs can
    /// be suspended. For a callee without a frame to tag (a native, a callable
    /// table, a non-callable value) and for a protected call made by
    /// `callValue`; `pcall(f)` from an instruction runs as a protected frame
    /// instead (`catchProtected`). Writes `out[0] = ok` and the results or the
    /// error after it; returns how many values it wrote.
    ///
    /// On a **catchable** fault the error value is `pending_error`, or for a
    /// bare runtime fault (`nil + 1`) synthesized from the still-live faulting
    /// frames before they are discarded. Non-catchable faults (OOM,
    /// effect-log integrity) propagate unchanged, so a program can never
    /// observe heap pressure or mask a replay divergence. `xpcall`'s handler
    /// runs before the unwind, on top of the faulting frames (Lua semantics),
    /// so `debug.traceback` in it sees where the error happened; a catchable
    /// fault in the handler gives `"error in error handling"` (it never runs
    /// twice), a non-catchable one propagates.
    pub fn protectedCallSync(self: *Vm, kind: Protect, args: []const Value, out: []Value) Error!usize {
        std.debug.assert(kind != .none and args.len >= kind.shift() and out.len >= 1);
        const f = args[0];
        const handler: ?Value = if (kind == .xpcall) args[1] else null;
        const call_args = args[kind.shift()..];
        const entry_depth = self.depth;
        const entry_top = self.stack_top;
        // Doc 61 §4.2: the surviving frame's in-flight flag, captured before
        // any re-entry; an error leaves it set, and each discard restores it.
        const entry_in_flight = entry_depth > 0 and self.frames[entry_depth - 1].in_flight;
        const results = out[1..];
        // Doc 86 §5.4: a debug session counts an error raised in here as
        // caught.
        if (self.debug) |d| try d.protect_enter(d.ctx, self);
        defer if (self.debug) |d| d.protect_leave(d.ctx, self);
        const produced = self.callValue(f, call_args, results) catch |err| {
            if (!catchable(err)) return err;
            // Still at the faulting depth (`callValue` does not unwind): the
            // value comes from the live frames, before the boundary returns.
            // A value that can't be called raised before any frame, so the
            // live frames would describe the `pcall` call: name it here.
            var msg_buf: [64]u8 = undefined;
            const errval = if (self.pending_error) |pe| pe else if (!self.isCallable(f))
                try self.heap.internValue(std.fmt.bufPrint(&msg_buf, "attempt to call a {s} value", .{f.typeName()}) catch unreachable)
            else
                try self.synthErrorValue(err);
            self.pending_error = null;
            // Doc 86 §5.4: a native `f` raised it, or `f` could not be
            // called; an error from a Lua `f` was seen in its dispatch.
            if (self.debug) |d| d.onRaise(self, err, errval);
            out[0] = Value.boolean(false);
            var n: usize = 1;
            if (handler) |h| {
                const err_limits = self.enterErrorLimits();
                defer err_limits.restore(self);
                // `callValue` lays the handler's window above the faulting
                // registers and marks the top faulting frame in flight for
                // its run (doc 61 §4.4).
                const raises_before = if (self.debug) |d| d.raises else 0;
                n = self.callValue(h, &.{errval}, results) catch |herr| blk: {
                    if (!catchable(herr)) return herr;
                    // Doc 86 §5.4: a native handler's own error.
                    if (self.debug) |d| d.onNativeRaise(self, h, raises_before, herr, null);
                    self.pending_error = null;
                    if (results.len > 0) results[0] = try self.heap.internValue("error in error handling");
                    break :blk 1;
                };
            } else if (results.len > 0) results[0] = errval;
            // Doc 76 §6.3: the faulting frames' `__close`s get the error the
            // call returns, and an error one raises replaces it. Non-catchable
            // faults propagate at once with the frames still live.
            const kept = results[0..@min(n, results.len)];
            const closed = try self.closeUnwound(entry_depth, if (kept.len > 0) kept[0] else errval, kept, true);
            // Discard the faulting (and handler) frames, closing their open
            // upvalues first so an escaped closure keeps its value once
            // `stack_top` drops below their slots.
            self.closeUpvaluesFrom(entry_top);
            self.dropRegionActivationsFromDepth(entry_depth);
            self.depth = entry_depth;
            self.stack_top = entry_top;
            if (entry_depth > 0) self.frames[entry_depth - 1].in_flight = entry_in_flight;
            self.retireFinalCut(); // doc 21: the unwind reuses the stack
            if (closed) |e2| {
                n = 1;
                if (results.len > 0) results[0] = e2;
            }
            return @min(out.len, 1 + n);
        };
        std.debug.assert(self.pending_error == null);
        out[0] = Value.boolean(true);
        return @min(out.len, 1 + produced);
    }

    /// Is `v` a function (a closure or a native), as Lua's `ttisfunction`.
    fn isFunction(v: Value) bool {
        return v.isHeap() and (v.heapType() == .function or v.heapType() == .native);
    }

    /// May `v` be called: a function, or a value with `__call`.
    fn isCallable(self: *Vm, v: Value) bool {
        if (isFunction(v)) return true;
        return !self.metamethod(v, self.mm.call).isNil();
    }

    /// Turn a runtime fault (a non-`LuaError` Error raised with no `pending_error`)
    /// into the interned message string that becomes the caught error value. Reuses
    /// `describeFault`'s located-message synthesis against the **still-live**
    /// faulting frames — so it MUST run before the catcher restores `depth`. Reads
    /// only deterministic state (opcodes, operand types, source spans), so the same
    /// fault yields the same value bytes across all tiers and record/replay.
    pub fn synthErrorValue(self: *Vm, e: Error) Error!Value {
        var scratch: MsgScratch = undefined;
        scratch.init(self.gpa);
        defer scratch.deinit();
        return self.heap.internValue(try self.synthErrorText(e, scratch.allocator()));
    }

    /// The text of the error value a catcher of `e` will see, made in
    /// `arena` without touching the heap: `pending_error` rendered as a
    /// value (`renderErrorValue`, so no `__tostring` runs), or what
    /// `synthErrorValue` would intern. Same calling rule as `describeFault`.
    /// For the debugger's error stops (doc 86 §5.4).
    pub fn faultText(self: *Vm, e: Error, arena: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
        if (self.pending_error) |pe| return renderErrorValue(pe, arena);
        return self.synthErrorText(e, arena);
    }

    fn synthErrorText(self: *Vm, e: Error, a: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
        const fault = try self.faultSummary(e, a);
        // A raised value (`error`/`assert`/`badArg`) already carries its own
        // `chunk:line:`; intern it verbatim. A bare runtime fault (`nil + 1`,
        // indexing nil, a native's generic bad-argument) is reported by Lua with a
        // `chunk:line:` prefix on the *caught* value too — prepend it from the
        // fault's chunk and line. Deterministic: the chunk name is static and
        // the line derives from a source offset.
        if (fault.self_located or fault.line == 0 or self.depth == 0)
            return fault.message;
        return std.fmt.allocPrint(a, "{s}:{d}: {s}", .{ fault.chunk, fault.line, fault.message });
    }

    /// Run one stop-the-world collection. Invoked only at the dispatch-loop
    /// safepoint. The VM supplies the root set — everything a running program can
    /// still reach — and the heap owns the mark/sweep mechanism (`gc.zig`).
    ///
    /// Marking cannot fail once `beginCollect` reserves the worklist, so on the
    /// rare reservation OOM we skip the cycle: nothing has been coloured, the heap
    /// is untouched, and the program continues (the triggering allocation may
    /// still OOM on its own, which is reported normally).
    pub fn collect(self: *Vm) void {
        if (std.debug.runtime_safety) self.assertFrameShapesKnown();
        if (builtin.is_test) if (test_collect_probe) |probe| probe(self);
        self.heap.beginCollect() catch return;
        // Doc 63 §5.6/§5.7: every collection moves the epoch. A skipped cycle
        // (above) changed nothing, so it doesn't.
        self.heap.bumpHostEpoch();
        // The root set is defined once in `forEachRootHeader`; marking is just
        // "call `markHeader` on each root".
        self.forEachRootHeader(self.heap, gc.Heap.markHeader);
        // The keep-set is the running stack's until `walkSavedStacks`
        // reuses it, so scrub now (it depends on the keep-set only).
        self.scrubDeadRegisters();
        self.heap.traceAll();
        self.walkSavedStacks();
        self.invalidateDeadTraceConsts();
        self.heap.sweep();
    }

    /// Doc 61 §7.1 item 2: trace constant pools are not roots, so between
    /// mark and sweep every trace, and the in-flight recording, that names a
    /// constant the sweep will free goes first. A trace is retired through
    /// the batch path; the recording is cancelled (`cancelRecording`). No trace
    /// code is on the stack here (collection runs only at the tier-0
    /// safepoint or from `mh_collect`), so nothing observes the retirement
    /// mid-flight. One colour read per heap constant; the doomed list was
    /// reserved at publish, so nothing here allocates for it.
    fn invalidateDeadTraceConsts(self: *Vm) void {
        const ts = &self.trace;
        std.debug.assert(!ts.registry.native_physical.inReplayWalk());
        if (ts.isRecording()) {
            for (ts.rec.consts.items) |v| {
                if (v.isHeap() and gc.Heap.willFree(v.asHeap())) {
                    ts.cancelRecording(.const_swept);
                    break;
                }
            }
        }
        const doomed = &ts.registry.batch_scratch;
        doomed.clearRetainingCapacity();
        for (ts.registry.cache.items) |t| {
            for (t.code.heap_consts) |i| {
                if (gc.Heap.willFree(t.code.consts[i].asHeap())) {
                    // Doc 63 F3 (restated, §5.10): a doomed trace is not
                    // executing, or it is the trace a suspended host call runs.
                    std.debug.assert(ts.executing != t or ts.suspended_trace == t);
                    const dying = t.code.consts[i];
                    const bytes: []const u8 = if (dying.heapType() == .string) string.String.fromHeader(dying.asHeap()).bytes() else "";
                    ts.dbg("const-swept: t={d} const={d} type={s} bytes=\"{s}\"", .{ t.id, i, @tagName(dying.heapType()), bytes });
                    doomed.appendAssumeCapacity(t);
                    break;
                }
            }
        }
        ts.removeTraces(doomed.items);
        doomed.clearRetainingCapacity();
    }

    /// Test builds only: called at the start of every `collect` on this
    /// thread, to observe the frame state a collection sees (doc 61 §4.1's
    /// innermost pc). Thread-local, so VMs on other threads are unaffected;
    /// `collect` never reads it outside test builds.
    pub threadlocal var test_collect_probe: ?*const fn (*Vm) void = null;

    /// Doc 61 §4: the shape of a live frame at a collection, read from
    /// recorded state (`in_flight`, `pc`, the opcode before `pc`), never
    /// guessed. It names the pc whose `Proto.reg_live` row is the frame's
    /// mask.
    pub const FrameShape = struct {
        kind: Kind,
        /// The mask row: `live_in[pc]` (§4.1, §4.2), intersected with
        /// `[0, call_a)` for `.suspended_call` (§4.3).
        pc: usize,
        /// `.suspended_call` only: the base `a` of the `.call` at `pc - 1`.
        call_a: u16 = 0,

        pub const Kind = enum {
            /// §4.1: the top frame, between instructions (`pc` is the next
            /// one) or inside one that runs no other code.
            innermost,
            /// §4.2: inside instruction `pc`, which is running other code.
            in_flight,
            /// §4.3: below the top, one past the `.call` that pushed the frame
            /// above it.
            suspended_call,
            /// §4.5: none of the above; the frame is scanned whole.
            unknown,
        };
    };

    pub fn frameShape(self: *const Vm, i: usize) FrameShape {
        std.debug.assert(i < self.depth);
        const f = &self.frames[i];
        if (f.in_flight) return .{ .kind = .in_flight, .pc = f.pc };
        if (i == self.depth - 1) return .{ .kind = .innermost, .pc = f.pc };
        const code = f.closure.proto.code;
        // `pc == 0` would read before the code; no `.call` can precede it.
        if (f.pc == 0 or f.pc > code.len) return .{ .kind = .unknown, .pc = f.pc };
        const call = bytecode.callOperandsOf(code[f.pc - 1]) orelse return .{ .kind = .unknown, .pc = f.pc };
        return .{ .kind = .suspended_call, .pc = f.pc, .call_a = call.a };
    }

    /// Doc 61 §4.5: every frame of a maskable proto lands in a known shape,
    /// with its mask pc inside the code. Checked at every collection in
    /// safety builds (the gc-stress test legs collect at every safepoint).
    fn assertFrameShapesKnown(self: *const Vm) void {
        for (0..self.depth) |i| {
            const proto = self.frames[i].closure.proto;
            if (!proto.maskable) continue;
            const shape = self.frameShape(i);
            // The mask row `live_in[pc]` must exist (a `.call` is never a
            // proto's last instruction: the compiler ends every body in
            // `ret`/`halt`).
            const in_code = shape.kind != .unknown and shape.pc < proto.code.len;
            if (!in_code) std.debug.panic("doc 61: frame {d}/{d} ({s}) has no known shape: {s} at pc {d} of {d}", .{
                i, self.depth, proto.name, @tagName(shape.kind), shape.pc, proto.code.len,
            });
        }
        // §6.2: every window lies below `stack_top`, so whatever is parked at
        // `stack_top` (P3) or above it sits in a gap, never in a masked window.
        if (self.depth > 0) {
            const f = &self.frames[self.depth - 1];
            std.debug.assert(f.base + f.closure.proto.num_registers <= self.stack_top);
        }
    }

    /// Doc 61 §4: the masked part of frame `i`'s window: `live_in` at the
    /// frame's shape pc, cut at `limit` window-relative registers. Null when
    /// the frame is kept whole (§4.5: a non-maskable proto or an unknown
    /// shape). `fillKeep` adds varargs spans and open upvalues on top.
    const FrameMask = struct { row: []const u64, limit: usize };

    fn frameMask(self: *const Vm, i: usize) ?FrameMask {
        const f = &self.frames[i];
        const proto = f.closure.proto;
        if (!proto.maskable) return null;
        const shape = self.frameShape(i);
        if (shape.kind == .unknown or shape.pc >= proto.code.len) return null;
        const nreg: usize = proto.num_registers;
        const limit: usize = switch (shape.kind) {
            // §4.3: slots at or above the call base are not yet the caller's.
            .suspended_call => shape.call_a,
            // §5 (B): inside a multret consumer, only its dynamic span was
            // written. The opcode recorded its end before anything in it can
            // fail. A frame in flight at a consumer is always inside it: no
            // suspend point or host entry sits between a producer and its
            // consumer (`reg_top_pending`), so `pc` never names one that has
            // not started.
            .in_flight => blk: {
                const call = bytecode.callOperandsOf(proto.code[shape.pc]);
                break :blk if (call != null and call.?.b == bytecode.all_results) f.multret_top else nreg;
            },
            .innermost, .unknown => nreg,
        };
        return .{ .row = proto.reg_live.row(@intCast(shape.pc)), .limit = @min(limit, nreg) };
    }

    /// Doc 21 Phase A: the published final cut, if it still describes this VM.
    /// All upvalues are closed before every pop, so open ones mean invalid
    /// metadata. Any miss returns null, and `fillKeep` then keeps the whole
    /// depth-0 stack, the fail-safe.
    pub fn validFinalCut(self: *const Vm) ?FinalCut {
        if (self.depth != 0) return null;
        const fc = self.final_cut orelse return null;
        if (fc.stack_top != self.stack_top) return null;
        if (@as(usize, fc.result_base) + fc.result_count > self.stack_top) return null;
        if (self.open_upvalues.items.len != 0) return null;
        return fc;
    }

    /// Invalidate the final cut before anything reuses the stack (a host
    /// reentry, a fresh run, a C-API fault). At a validated cut every slot
    /// outside the result span is dead: capture tombstoned it, and a restored
    /// VM holds nil there. Nil it here as well. Otherwise, once the cut is
    /// gone, `fillKeep` keeps the old prefix whole and roots the stale values
    /// the restored VM never had (Codex review of doc 61 Phase K). O(stack_top)
    /// once per finished run; later clears find no cut.
    /// Drop every frame above `entry_depth`, and the stack above `entry_top`,
    /// after an unwinding error: close their open upvalues first, so an
    /// escaped closure keeps its value once the slots are reused.
    /// Leave a run that did not finish idle: every frame gone, no error or
    /// multiple-result pair pending, as a host leaves the VM after an error
    /// it has handled. The VM can run again.
    pub fn abandonRun(self: *Vm) void {
        std.debug.assert(self.depth_limit == max_call_depth and self.reg_limit == stack_slots);
        self.clearUncaughtFault();
        self.pending_error = null;
        self.reg_top_pending = false;
        self.unwindTo(0, 0);
    }

    pub fn unwindTo(self: *Vm, entry_depth: u32, entry_top: usize) void {
        if (entry_depth == 0 and entry_top == 0) {
            std.debug.assert(self.depth_limit == max_call_depth and self.reg_limit == stack_slots);
        }
        self.closeUpvaluesFrom(entry_top);
        self.dropRegionActivationsFromDepth(entry_depth);
        self.depth = entry_depth;
        self.stack_top = entry_top;
        self.retireFinalCut(); // doc 21: the unwind reuses the stack
    }

    pub fn retireFinalCut(self: *Vm) void {
        if (self.validFinalCut()) |fc| {
            const end = @as(usize, fc.result_base) + fc.result_count;
            self.fillNil(0, fc.result_base);
            self.fillNil(end, self.stack_top - end);
        }
        self.setFinalCut(null);
    }

    /// Doc 61 §6.1/§6.2: fill `keep` (at least `stack_top / 64` rounded up
    /// words) over `[0, stack_top)`. At a validated final state
    /// (`validFinalCut`) only the top-level result span is kept: nothing
    /// reads the rest before the stack is reused, which clears the cut.
    /// Otherwise gaps between windows (host argument regions, parked callees,
    /// dynamic spans) and unmasked windows are kept whole. A masked window
    /// keeps its frame's mask, every frame's varargs span and every open
    /// upvalue's slot. All windows are cleared before any mask is ORed in, so
    /// even overlapping windows could only keep more, never drop a slot
    /// another frame needs. O(stack_top / 64 + Σ window words + aliases), no
    /// allocation. The collector fills `gc_keep`; keyframe capture fills its
    /// own buffer and tombstones the rest (Phase K), so both drop exactly the
    /// same slots, and a restored VM, which re-derives the cut, keeps the
    /// same ones.
    pub fn fillKeep(self: *const Vm, keep_buf: []u64) void {
        const top = self.stack_top;
        const keep = keep_buf[0 .. (top + 63) / 64];
        if (self.validFinalCut()) |fc| {
            @memset(keep, 0);
            setBitRange(keep, fc.result_base, @as(usize, fc.result_base) + fc.result_count);
            return;
        }
        @memset(keep, ~@as(u64, 0));
        for (0..self.depth) |i| {
            if (self.frameMask(i) == null) continue;
            const f = &self.frames[i];
            const hi = @min(f.base + f.closure.proto.num_registers, top);
            if (f.base < hi) clearBitRange(keep, f.base, hi);
        }
        for (0..self.depth) |i| {
            const f = &self.frames[i];
            if (self.frameMask(i)) |m| {
                if (f.base < top) orBitsAt(keep, f.base, m.row, @min(m.limit, top - f.base));
            }
            if (f.varargs_count > 0 and f.varargs_base < top)
                setBitRange(keep, f.varargs_base, @min(f.varargs_base + f.varargs_count, top));
            // Doc 68 §5: a protected frame's parent is suspended at the
            // `pcall`, and its mask stops at the call base. The call's own
            // slots there hold `true` (in the `pcall` slot), `xpcall`'s
            // handler and the callee. The return keeps `true` and a catch
            // reads the handler, so they stay whole.
            if (f.ctl.protect != .none) {
                const lo = self.frames[i - 1].base + f.ret_dest - 1;
                if (lo < top) setBitRange(keep, lo, @min(lo + 1 + f.ctl.protect.shift(), top));
            }
        }
        for (self.open_upvalues.items) |ou| {
            if (ou.index < top) keep[ou.index / 64] |= @as(u64, 1) << @intCast(ou.index % 64);
        }
    }

    /// Bit `i` is set when register `at + i` has tag `tag`. `at` is a
    /// multiple of 64 below `stack_slots` (itself a multiple of 64), so the
    /// 64-tag block is in bounds. One vector compare per 64 registers keeps
    /// both register passes of a collection a linear scan of the tag bytes.
    inline fn tagMask(self: *const Vm, at: usize, tag: value.Tag) u64 {
        const block: @Vector(64, u8) = self.tags[at..][0..64].*;
        return @bitCast(block == @as(@Vector(64, u8), @splat(@backingInt(tag))));
    }

    /// `cb` on every kept register holding a heap value, in stack order. A
    /// `row_view` (doc 14) is not a heap value but borrows its parent grid
    /// table's cells, so it roots that table, as `Heap.markValue` has it.
    fn forEachKeptRegister(self: *Vm, ctx: anytype, comptime cb: fn (@TypeOf(ctx), *object.GcHeader) void) void {
        const top = self.stack_top;
        for (self.gc_keep[0 .. (top + 63) / 64], 0..) |word, wi| {
            const at = wi * 64;
            const refs = self.tagMask(at, .heap_ref) | self.tagMask(at, .row_view);
            var w = word & lowBits(top - at) & refs;
            while (w != 0) : (w &= w - 1) {
                const v = self.regGet(at + @ctz(w));
                cb(ctx, if (v.isRowView()) v.rowViewParent() else v.asHeap());
            }
        }
    }

    /// Doc 61 §6.4: nil every register below `stack_top` that the last
    /// `.gc` walk did not keep. Each is a window slot dead at its frame's
    /// pc, written before any read on every path from there, so the program
    /// cannot see the nil; afterwards no register points to a swept object,
    /// and every tier holds the same nil.
    fn scrubDeadRegisters(self: *Vm) void {
        const top = self.stack_top;
        const nil = Value.nil();
        for (self.gc_keep[0 .. (top + 63) / 64], 0..) |word, wi| {
            const at = wi * 64;
            // A dead slot already nil (every one scrubbed before and not
            // written since) needs no store, so a steady state stores
            // almost nothing.
            var dead = ~word & lowBits(top - at) & ~self.tagMask(at, .nil);
            while (dead != 0) : (dead &= dead - 1) self.regSet(at + @ctz(dead), nil);
        }
    }

    /// Roots 2–4 below, for the stack whose state is loaded: the kept
    /// registers, each active frame's closure, the open upvalue cells.
    fn forEachStackRoot(self: *Vm, ctx: anytype, comptime cb: fn (@TypeOf(ctx), *object.GcHeader) void) void {
        self.fillKeep(self.gc_keep);
        self.forEachKeptRegister(ctx, cb);
        for (self.frames[0..self.depth]) |f| cb(ctx, @constCast(&f.closure.header));
        for (self.open_upvalues.items) |ou| cb(ctx, &ou.cell.header);
    }

    /// Doc 73 §5.1: mark and scrub every stack that isn't running — the
    /// main one while a coroutine runs, and each suspended or waiting
    /// coroutine the mark reached (`Heap.threads_to_walk`) — by loading its
    /// state and walking it like the running one, so doc 61's masks apply
    /// unchanged. Each walk can reach more coroutines; the loop ends when
    /// none is left. Allocates nothing: `gc_keep` is reused stack by stack.
    fn walkSavedStacks(self: *Vm) void {
        var running: coroutine.SavedContext = undefined;
        coroutine.save(self, &running);
        if (self.current != null) self.walkSavedStack(&self.main_saved);
        while (self.heap.threads_to_walk.pop()) |h| self.walkSavedStack(&coroutine.Thread.fromHeader(h).saved);
        coroutine.load(self, &running);
    }

    fn walkSavedStack(self: *Vm, saved: *const coroutine.SavedContext) void {
        coroutine.load(self, saved);
        // Doc 61 §4.5 holds for a stack that isn't running too: its top
        // frame is in flight in the resume or yield that switched away.
        if (std.debug.runtime_safety) self.assertFrameShapesKnown();
        self.forEachStackRoot(self.heap, gc.Heap.markHeader);
        self.scrubDeadRegisters();
        self.heap.traceAll();
    }

    /// Visit every GC root that is a heap object, invoking `cb(ctx, header)` once
    /// per root edge. This is the **single source of truth** for "what is live
    /// from outside the heap", driven by the collector (`collect`, with
    /// `cb = markHeader`). Keyframe capture does not walk roots: it serializes
    /// every unswept object (doc 61 Phase K). A non-heap root `Value` (a scalar
    /// register/const) is skipped here — `cb` only ever sees heap headers.
    ///
    /// Roots, in a fixed order:
    ///   1. globals — user globals and the installed natives (e.g. `print`),
    ///      plus their interned name keys.
    ///   2. the registers the doc 61 keep-set names (`fillKeep`); `collect`
    ///      scrubs the rest before the sweep.
    ///   3. the closures executing in each active frame (`frames[0..depth]` —
    ///      keeps their proto constants reachable).
    ///   4. open upvalue cells (live by construction — about to be closed).
    ///   5. (none — trace constants are NOT roots in either walk; doc 61 §7.1.)
    ///      Rooting a trace's const pool made liveness tier-dependent: a string
    ///      only a trace names survived in the JIT legs and was swept in tier-0,
    ///      so a later re-intern took a different object id. Instead `collect`
    ///      retires every trace (and cancels the recording) that names a
    ///      constant the sweep will free (`invalidateDeadTraceConsts`), so
    ///      liveness is identical in every tier and no trace keeps a dangling
    ///      constant.
    ///   (The effect log roots nothing: it keeps a string result as bytes and
    ///   a replay interns them when it consumes the entry, doc 86 §6.1.)
    pub fn forEachRootHeader(
        self: *Vm,
        ctx: anytype,
        comptime cb: fn (@TypeOf(ctx), *object.GcHeader) void,
    ) void {
        cb(ctx, &self.globals.header);
        self.forEachStackRoot(ctx, cb);
        // Doc 73: the running coroutine, and through its `resumer` links the
        // ones waiting on it. Stacks that aren't running are walked by
        // `collect` (`walkSavedStacks`).
        if (self.current) |t| cb(ctx, &t.header);
        if (self.main_thread) |t| cb(ctx, &t.header);
        // Host-retained chunks (docs/design/03 §"Chunk-constant rooting"): keep a
        // compiled-but-not-yet-run chunk's interned constants alive across the
        // compile→run window.
        for (self.retained_chunks.items) |proto| rootProtoConsts(proto, ctx, cb);
        // Loaded chunks (docs/design/19) are NOT re-rooted here: a
        // `load`/`loadfile`/`dofile`/`require` chunk's protos are VM-owned until
        // deinit, and `appendLoadedChunk` pinned their interned constants once
        // (sweep never frees a pinned object). Walking every loaded tree every
        // cycle made GC cost grow with every `load`/`mh_eval`. The pin also means
        // a trace const over a loaded proto never dooms its trace
        // (`Heap.willFree` excludes pinned).
        //
        // Embedding (doc 59 §3.3): host-held refs and parked C-boundary results
        // (freed ref slots hold nil, so no stale marks).
        for (self.host_refs.items) |slot| if (slot.value.isHeap()) cb(ctx, slot.value.asHeap());
        for (self.parked_inline[0..self.parked_inline_len]) |v| if (v.isHeap()) cb(ctx, v.asHeap());
        for (self.parked_results.items) |v| if (v.isHeap()) cb(ctx, v.asHeap());
        // 7. the in-flight Lua error value — rooted while parked between a raise and
        //    its catch. Load-bearing for the `xpcall` handler path, which allocates
        //    (and so may collect) while the error value waits to be handed over.
        if (self.pending_error) |ev| if (ev.isHeap()) cb(ctx, ev.asHeap());
        if (self.act_seed) |seed| for (seed.values) |v| if (v.isHeap()) cb(ctx, v.asHeap());
        // 8. metamethod-dispatch roots: every interned metamethod-name string and
        //    the shared string metatable. Referenced from the VM (not `globals`),
        //    so they must be marked explicitly or a collection mid-dispatch would
        //    sweep them. All `nil`/`null` in a bare VM, so the guards skip them.
        inline for (@typeInfo(MetamethodNames).@"struct".field_names) |name| {
            const v = @field(self.mm, name);
            if (v.isHeap()) cb(ctx, v.asHeap());
        }
        for (self.type_names) |v| if (v.isHeap()) cb(ctx, v.asHeap());
        for (self.subtype_names) |v| if (v.isHeap()) cb(ctx, v.asHeap());
        if (self.string_metatable) |smt| cb(ctx, &smt.header);
        // 9. the file metatable and the default input/output handles (doc 65).
        if (self.file_metatable) |fmt| cb(ctx, &fmt.header);
        if (self.file_methods) |t| cb(ctx, &t.header);
        for (self.lib_natives) |n| if (n) |nat| cb(ctx, &nat.header);
        if (self.io_input) |f| cb(ctx, &f.header);
        if (self.io_output) |f| cb(ctx, &f.header);
        // 10. the task library (doc 73 §7) and the `aio` operations (§7.6).
        if (self.task_lib) |t| cb(ctx, &t.header);
        if (self.aio_ops) |t| cb(ctx, &t.header);
    }

    /// The tier-0 dispatch loop over the **explicit** call stack. Runs the top
    /// frame (`frames[depth-1]`), pushing a frame on a Lua `call` and popping on
    /// `ret`/`halt` — no host-stack recursion — so execution can be **suspended at
    /// a safepoint and resumed**, which is the basis for mid-execution keyframe
    /// capture. The hot per-frame state (`proto`/`code`/`regs`/`base`/`pc`) is
    /// cached in locals and reloaded from the top frame after every push/pop.
    ///
    /// Returns `.finished` when the bottom (main) frame returns — carrying its
    /// `FrameResult` for `run` — or `.suspended` when `suspend_ctl` fires at a
    /// safepoint (all VM state left intact and capturable). `exec` may be called
    /// again to resume: it simply re-reads the top frame's cursor, so a freshly
    /// **restored** VM resumes by calling `exec` with no special entry point.
    ///
    /// Thin wrapper over the comptime-specialised `execImpl` (T3 hook-elision).
    /// Runs `.fast` (off-by-default prologue hooks compiled out) whenever no hook
    /// is live, else `.full`. A `switch_mode` request — recording armed mid-`.fast`
    /// (the next instruction needs the recording hook), or every hook cleared
    /// mid-`.full` — re-enters under the other mode at the parked cursor; it never
    /// reaches a caller. Both modes share one opcode body, so they cannot diverge.
    pub fn exec(self: *Vm) Error!ExecOutcome {
        // Doc 21 Phase A: public `exec` is the SINGLE publication authority for
        // `final_cut` — `run`/`start` route through here, while a reentrant
        // depth-0 `callValue` uses private `execWith` and therefore never
        // stamps (codex doc-21 B-1: the stop-depth pop alone cannot tell the
        // two apart). The root window base is 0 by construction for every
        // sanctioned entry (`run`/`start` push at 0; restore enforces
        // `frames[0].base == 0` via FrameWindowMismatch) — cache-and-validate
        // it here rather than trusting it, and never read the popped frame's
        // stale storage afterwards.
        // The root frame is the main stack's, which a stop inside a
        // coroutine (doc 73) left saved.
        // A VM restored inside a host entry resumes through
        // `resumeHostEntry`, never here (doc 86 §9.6).
        std.debug.assert(self.host_entry == null);
        const main_depth = if (self.current == null) self.depth else self.main_saved.depth;
        const main_frames = if (self.current == null) self.frames else self.main_saved.frames;
        const root_base_ok = main_depth >= 1 and main_frames[0].base == 0;
        // Doc 73 §7: a resume inside the task drain, not the main chunk.
        const draining = main_depth >= 1 and self.isTaskDrain(main_frames[0].closure);
        // Doc 63 §5.6: every guest execution moves the epoch. `run`, `start`
        // and a resume reach the dispatch loop here, not via `execWithEntry`.
        self.pkg_map_locked = true;
        self.heap.bumpHostEpoch();
        // After a stop inside a coroutine, the dispatch resumes it; the main
        // stack is the context this dispatch belongs to either way.
        var outcome = self.execWith(1, null) catch |err| return self.closeUncaught(err);
        // The main chunk returned, having started tasks: run them.
        if (outcome == .finished and self.depth == 0 and root_base_ok and !draining and self.task_lib != null)
            outcome = try self.startTaskDrain(outcome.finished);
        if (outcome == .finished and self.depth == 0 and root_base_ok) {
            const fr = outcome.finished;
            // Codex doc-21 B-6: an `all_results` return resolves its count from
            // the dynamic `reg_top`, so the span can extend past the static
            // root window that `stack_top` covers after the pop — and capture
            // serializes only `stack[0..stack_top]`, which would silently drop
            // the surplus results. Raise `stack_top` over the span BEFORE
            // publishing so every returned value is rooted and capturable;
            // an out-of-capacity span publishes nothing (fail-safe: capture
            // then masks nothing, exactly today's behaviour).
            const result_end = @as(usize, fr.reg) + fr.count;
            if (result_end <= self.regCapacity()) {
                if (result_end > self.stack_top) self.stack_top = result_end;
                self.setFinalCut(.{
                    .result_base = fr.reg,
                    .result_count = fr.count,
                    .stack_top = @intCast(self.stack_top),
                });
            }
        }
        return outcome;
    }

    /// Swap `Vm.uncaught_fault` across a nested host entry (paired with `restoreUncaughtFault`).
    pub fn swapUncaughtFault(self: *Vm, next: ?UncaughtFault) ?UncaughtFault {
        const prev = self.uncaught_fault;
        self.uncaught_fault = next;
        return prev;
    }

    /// Free any active `Vm.uncaught_fault` and restore the outer entry's `prev`.
    pub fn restoreUncaughtFault(self: *Vm, prev: ?UncaughtFault) void {
        self.clearUncaughtFault();
        self.uncaught_fault = prev;
    }

    fn clearUncaughtFault(self: *Vm) void {
        if (self.uncaught_fault) |uf| {
            self.gpa.free(uf.frames);
            self.uncaught_fault = null;
        }
    }

    /// Doc 76 §6.2/§6.5: an error that leaves the main stack closes its pending
    /// to-be-closed variables, top frame first, as the `pcall` `lua.c` runs a
    /// chunk under does. Before `closeUnwound` unwinds frames above each
    /// handler, `closeEscaped` captures the pre-unwind traceback and leaf site
    /// in `uncaught_fault` so the host still reports where the original error
    /// happened even if a `__close` replaces the error value.
    fn closeUncaught(self: *Vm, err: Error) Error {
        if (self.current != null) return err;
        self.clearUncaughtFault();
        return self.finishUncaughtError(self.closeEscaped(0, err, true));
    }

    /// Doc 76 §6.2, doc 59 §3.6: what every host entry does first with an
    /// error `err` its guest code raised, the frames above `entry_depth`
    /// still live: run the guest code the error has left to run. That is the
    /// pending `__close` handlers, then an error object's `__tostring`, whose
    /// text becomes the pending error: the host sees an error as text, and
    /// what renders it after this runs no guest code, so a replay, which
    /// renders nothing, runs what the live entry ran (doc 86 §9.6). Returns
    /// the error the entry ends with, which may be another kind: a handler
    /// can call `os.exit`. An error nothing may catch runs nothing. The
    /// caller unwinds.
    pub fn escapeHostEntry(self: *Vm, entry_depth: u32, err: Error) Error {
        const final = self.closeEscaped(entry_depth, err, true);
        self.reg_top_pending = false;
        return self.finishUncaughtError(final);
    }

    /// Commit uncaught error text before handing control to the reporter. Replay
    /// runs the same conversion even when it has no reporter. Protected calls
    /// retain the original value as long as the error stays inside the program.
    fn finishUncaughtError(self: *Vm, final: Error) Error {
        if (final != Error.LuaError) return final;
        const ev = self.pending_error orelse return final;
        const text = self.uncaughtToString(ev) catch |e| blk: {
            if (!catchable(e)) return e;
            break :blk null;
        };
        if (text) |t| {
            self.pending_error = t;
        } else if (ev.isRowView() or (ev.isHeap() and ev.heapType() != .string)) {
            var buf: [128]u8 = undefined;
            const bytes = io.programValueText(&buf, self.heap, ev) catch return Error.OutOfMemory;
            self.pending_error = self.heap.internValue(bytes) catch return Error.OutOfMemory;
        }
        return final;
    }

    /// Leaf call site `faultSummary` associates with `err` on the live stack.
    fn faultLeafSite(self: *Vm, err: Error) ?CallSite {
        if (err == Error.LuaError) return self.callSiteAt(1);
        if (self.depth == 0) return null;
        const frame = &self.frames[self.depth - 1];
        const proto = frame.closure.proto;
        if (frame.pc >= proto.code.len) return null;
        if (native_act.kindOf(proto) != null and self.depth >= 2) return self.siteOf(self.depth - 2);
        return self.siteOf(self.depth - 1);
    }

    /// Close the pending to-be-closed variables of frames `[entry_depth,
    /// depth)`, which `err` is about to discard, as `pcall` does, and return
    /// the error it is then: with variables to close, a `LuaError` holding
    /// the value the closes got, since a close can write the registers and
    /// tables `describeFault` would read a bare fault's message from. When
    /// `capture` is set, save the pre-unwind traceback and leaf site before
    /// any frame is discarded so `describeFault` can report the original site
    /// even if a `__close` replaces the error.
    fn closeEscaped(self: *Vm, entry_depth: u32, err: Error, capture: bool) Error {
        if (!catchable(err) or !holdsTbc(self.frames[entry_depth..self.depth])) return err;
        const errval = self.pending_error orelse (self.synthErrorValue(err) catch |e| return e);
        if (capture) {
            const cs = self.faultLeafSite(err);
            const frames = self.backtraceFrames(self.gpa, .running) catch |e| return e;
            self.clearUncaughtFault();
            self.uncaught_fault = .{
                .frames = frames,
                .chunk = if (cs) |c| c.proto.chunk else "?",
                .proto_id = if (cs) |c| c.proto.id else 0,
                .line = if (cs) |c| c.line else 0,
                .start = if (cs) |c| c.span.start else 0,
                .end = if (cs) |c| c.span.end else 0,
            };
        }
        // The closes run guest code: what faults in there is a new error.
        self.pending_error = null;
        self.reg_top_pending = false;
        const raised = self.closeUnwound(entry_depth, errval, &.{}, true) catch |e| return e;
        self.pending_error = raised orelse errval;
        return Error.LuaError;
    }

    /// Has any of `frames` a to-be-closed variable, open or not?
    fn holdsTbc(frames: []const CallFrame) bool {
        for (frames) |*f| {
            if (f.closure.proto.tbc_vars.len != 0) return true;
        }
        return false;
    }

    /// `exec`, bounded by a stop depth. The dispatch loop returns `.finished` the
    /// instant a `.ret`/`.halt` pops the frame at `stop_depth` (the top-level main
    /// frame for `stop_depth == 1`; a reentrant `callValue`'s nested top frame for
    /// `stop_depth == entry_depth + 1`). Threads `stop_depth` through the
    /// `switch_mode` re-entry so a mode flip mid-nested-run resumes the same bound.
    /// Host-entry fast path (doc 59): enter the dispatch chain for the frame
    /// `callValue` JUST pushed, building `ExecState` from the values it still
    /// holds in registers (`cl`/`cp`/`base`, pc = 0) instead of re-deriving
    /// the frame→closure→proto→code pointer chain through `execWith` →
    /// `execImpl`. That re-derivation is a serial dependent-load spine the
    /// boundary crossing pays on every entry; nothing else differs — same
    /// errdefers, same exit handling, and a `.switch_mode` (or a non-fast VM
    /// state) falls through to the general `execWith` loop.
    inline fn execWithEntry(self: *Vm, cl: *const Closure, cp: *const Proto, base: usize, stop_depth: u32) Error!ExecOutcome {
        // Doc 63 §5.6: guest execution entered from native code (`callValue`,
        // H1's `runPushedFrame`, H3's chain) can change anything a trace
        // relies on.
        self.heap.bumpHostEpoch();
        errdefer self.trace.clearPendingExitAnchor();
        errdefer self.trace.abortRaised(); // guarded no-op when idle (doc 26 D1a)
        const entry_ctx = self.current;
        if (self.runFastPath()) {
            const frame = &self.frames[self.depth - 1];
            var st: ExecState = .{
                .vm = self,
                .frame = frame,
                .closure = cl,
                .proto = cp,
                .code = self.cachedCodeFor(frame, cp), // doc 20 image
                .code_gen = self.trace.registry.entry_registry.image_gen,
                .base = base,
                .regs = self.frameWindow(base, cp.num_registers),
                .stop_depth = stop_depth,
                .step = undefined,
                .err = null,
                .entry_ctx = entry_ctx,
                .entry_stop = stop_depth,
            };
            self.trace.setRegionContext(self.depth, frame.call_seq);
            self.syncRegionCallerContext();
            switch (@call(.never_inline, chainEntry(.fast), .{ &st, 0, undefined, self, st.regs.tags, st.regs.payloads })) {
                .finished => {
                    self.trace.clearPendingExitAnchor();
                    return .{
                        .finished = switch (st.step) {
                            .finished => |fr| fr,
                            else => unreachable, // chain `.finished` always stamps `.step`
                        },
                    };
                },
                .suspended => {
                    self.trace.clearPendingExitAnchor();
                    return .suspended;
                },
                .switch_mode => {}, // mode flip parked `frame.pc`; general loop resumes
                // Only `resumeSync`'s dispatch stops at a yield.
                .yielded => unreachable,
                // Doc 68 §5: a caught error resumes in the protected
                // call's caller, in the general loop.
                .err => try self.catchExec(st.err.?, entry_ctx, stop_depth),
            }
        }
        // The nested errdefers in `execWith` re-run ours on an error edge;
        // both are idempotent (anchor clear, guarded abort).
        return self.execWith(stop_depth, entry_ctx);
    }

    /// `execLoop` for every entry but `resumeSync`, which alone sees a yield.
    fn execWith(self: *Vm, stop_depth: u32, entry_ctx: ?*coroutine.Thread) Error!ExecOutcome {
        return switch (try self.execLoop(stop_depth, entry_ctx)) {
            .finished => |fr| .{ .finished = fr },
            .suspended => .suspended,
            .yielded => unreachable,
        };
    }

    /// Run the dispatch entered in context `entry_ctx` (doc 73; the running
    /// one when the entry was made) until the frame at `stop_depth` of that
    /// context returns, a suspend stops it, or (`resumeSync`'s coroutine)
    /// it yields.
    fn execLoop(self: *Vm, stop_depth: u32, entry_ctx: ?*coroutine.Thread) Error!ExecStop {
        errdefer self.trace.clearPendingExitAnchor();
        // Doc 26 D1a: an error unwinding through the dispatch loop kills any
        // active recording — the raise is invisible to the recorded IR, so a
        // surviving recording would splice an enclosing pcall's continuation
        // onto the partial iteration. Guarded no-op when idle; suspension is a
        // normal return (`.suspended`), so suspend/resume recordings are
        // untouched.
        errdefer self.trace.abortRaised();
        while (true) {
            const attempt = if (self.runFastPath())
                self.execImpl(.fast, stop_depth, entry_ctx)
            else
                self.execImpl(.full, stop_depth, entry_ctx);
            const step = attempt catch |e| {
                // Doc 68 §5: caught by a protected frame of this
                // dispatch; its caller resumes after the call. Doc 73: or
                // the coroutine it happened in dies, and its resumer
                // resumes after the resume.
                try self.catchExec(e, entry_ctx, stop_depth);
                continue;
            };
            switch (step) {
                .finished => |fr| {
                    self.trace.clearPendingExitAnchor();
                    return .{ .finished = fr };
                },
                .suspended => {
                    self.trace.clearPendingExitAnchor();
                    return .suspended;
                },
                .yielded => {
                    self.trace.clearPendingExitAnchor();
                    return .yielded;
                },
                .switch_mode => continue,
            }
        }
    }

    /// Catch error `e` raised in a dispatch entered in `entry_ctx` with stop
    /// depth `stop_depth`. In the entry context that is `catchProtected`.
    /// In a coroutine the dispatch resumed (doc 73), a protected frame of
    /// the coroutine's catches it as anywhere else; with none, the
    /// coroutine dies and its resume returns `false, err` in its resumer.
    /// An error nothing may catch kills every coroutine between the running
    /// one and the entry context, and propagates from the entry context.
    ///
    /// Returns once something caught it. Otherwise fails with the error the
    /// dispatch ends with, which is not always `e`: a `wrap` function's call
    /// raises its coroutine's error again, as a `LuaError`.
    fn catchExec(self: *Vm, e: Error, entry_ctx: ?*coroutine.Thread, stop_depth: u32) Error!void {
        // Doc 86 §5.4: an error stop, before anything unwinds.
        if (self.debug) |d| d.onRaise(self, e, null);
        if (self.current != entry_ctx) return self.catchInCoroutine(e, entry_ctx, stop_depth);
        if (try self.catchProtected(e, stop_depth)) return;
        return e;
    }

    /// Doc 68 §5/§7.1: catch error `e`, unwinding out of a dispatch bounded
    /// by `stop_depth`, at the nearest protected frame (`ctl.protect`) this
    /// dispatch pushed: above its boundary frame `frames[stop_depth - 1]`,
    /// which `callValue` pushes untagged. Returns false, touching nothing,
    /// when there is none or `e` is not catchable (OOM, effect-log integrity:
    /// those always propagate, with the frames retained).
    ///
    /// On a catch it does what `execWith`'s errdefers and `protectedCallSync`
    /// do: the error value comes from the still-live faulting frames
    /// (`pending_error`, or `synthErrorValue`); `xpcall`'s handler runs on top
    /// of them, before the unwind, through `callValue` (so a suspend due
    /// inside a handler is still deferred). Then the protected frame and
    /// everything above it are discarded (upvalues closed, region activations
    /// dropped), the JIT forgets the raise (`abortRaised`,
    /// `clearPendingExitAnchor`), and `false, err` (or `false` and the
    /// handler's results) land where the call's `true, results…` would have,
    /// wired by the frame's `ret_dest`/`ret_count`. The parent's `pc` is
    /// already past its call, so the caller resumes dispatch there. An error
    /// from the handler run itself propagates out of here.
    noinline fn catchProtected(self: *Vm, e: Error, stop_depth: u32) Error!bool {
        @branchHint(.cold);
        if (!catchable(e) or stop_depth == 0 or self.depth <= stop_depth) return false;
        const p: u32 = blk: {
            var i = self.depth;
            while (i > stop_depth) {
                i -= 1;
                if (self.frames[i].ctl.protect != .none) break :blk i;
            }
            return false;
        };
        const f = &self.frames[p];
        const kind = f.ctl.protect;
        const parent = &self.frames[p - 1];
        // `pcall`'s callee slot (now `true`) is `dst - 1`; the values start
        // at `dst`, where `xpcall`'s handler waits.
        const dst = parent.base + f.ret_dest;
        const want = f.ret_count;
        const fbase = f.base;
        const errval = self.pending_error orelse try self.synthErrorValue(e);
        self.pending_error = null;
        // A fault never leaves a multret pending (its consumer clears the
        // flag before anything can fail), but the frames it belonged to are
        // about to go.
        self.reg_top_pending = false;
        // The values go through the scratch at `dst`: the handler runs above
        // the faulting frames, and the registers at `dst` are only written
        // once they are gone.
        const out = self.scratchOut(dst, self.regCapacity());
        var n: usize = 1;
        if (kind == .xpcall) {
            const err_limits = self.enterErrorLimits();
            defer err_limits.restore(self);
            // Lua runs the message handler before the stack unwinds, as a
            // call on top of the faulting frames, so `debug.traceback` in it
            // sees where the error happened. `callValue` marks the faulting
            // top frame in flight for the run (doc 61 §4.4) and lays the
            // handler's window above them.
            const handler = self.regGet(dst);
            const raises_before = if (self.debug) |d| d.raises else 0;
            n = self.callValue(handler, &.{errval}, out) catch |herr| blk: {
                // A non-catchable handler fault propagates unchanged, with
                // the frames still live; a catchable one becomes the fixed
                // message (the handler never runs twice).
                if (!catchable(herr)) return herr;
                // Doc 86 §5.4: a native handler's own error.
                if (self.debug) |d| d.onNativeRaise(self, handler, raises_before, herr, null);
                self.pending_error = null;
                out[0] = try self.heap.internValue("error in error handling");
                break :blk 1;
            };
        } else out[0] = errval;
        // Doc 76 §6.3: the discarded frames' `__close`s get the error the
        // call returns, and an error one raises replaces it. Non-catchable
        // faults propagate at once with the frames still live.
        const closed = try self.closeUnwound(p, out[0], out[0..n], true);
        // Discard the protected frame and the frames above it. Each sits
        // at or above the end of its window, so that is where their open
        // upvalues start; the parent (suspended at its `.call`) survives.
        self.closeUpvaluesFrom(fbase);
        self.dropRegionActivationsFromDepth(p);
        self.depth = p;
        self.stack_top = parent.base + parent.closure.proto.num_registers;
        self.retireFinalCut(); // doc 21: the unwind reuses the stack
        // What `execWith`'s errdefers do on an error edge: a recording
        // never sees the raise, so it must not splice the catch onto a
        // partial iteration.
        self.trace.abortRaised();
        self.trace.clearPendingExitAnchor();
        if (closed) |e2| {
            out[0] = e2;
            n = 1;
        }
        self.regSet(dst - 1, Value.boolean(false));
        if (want == bytecode.all_results) {
            self.scatterScratch(dst, dst + n);
            self.reg_top = dst + n;
            self.reg_top_pending = true;
        } else {
            const shown = @min(n, want);
            self.scatterScratch(dst, dst + shown);
            if (want > shown) self.fillNil(dst + shown, want - shown);
        }
        return true;
    }

    // ------------------------------------------------------------------------
    // Doc 73: coroutine switches. A coroutine resumed by an instruction runs
    // in the resumer's dispatch (`enterResume`, `enterYield`,
    // `opCoroutineReturn`, `catchInCoroutine`); one resumed from Zig runs in
    // a dispatch of its own (`resumeSync`).
    // ------------------------------------------------------------------------

    /// `n` values on the running stack from slot `lo`.
    const LaneSpan = struct {
        vm: *const Vm,
        lo: usize,
        n: usize,

        inline fn get(self: LaneSpan, i: usize) Value {
            return self.vm.regGet(self.lo + i);
        }
    };

    /// The `n` values of a Zig slice.
    const SliceSpan = struct {
        s: []const Value,
        n: usize,

        inline fn get(self: SliceSpan, i: usize) Value {
            return self.s[i];
        }
    };

    /// May the running coroutine yield? Not if a Zig frame was entered since
    /// it was resumed (Lua's "attempt to yield across a C-call boundary").
    pub fn canYield(self: *const Vm) bool {
        const co = self.current orelse return false;
        return self.native_reentry_depth == co.reentry_base;
    }

    /// Write a call's results into the stack of context `to`, which isn't
    /// running: `head` if there is one, then `vals`, at slot `dst`, as a
    /// call wanting `want` takes them (nil-padded, or all of them for
    /// `all_results`). Returns how many it wrote, the span an `all_results`
    /// call's `reg_top` covers. Writes nothing if they don't fit.
    fn writeAcross(to: *const coroutine.SavedContext, dst: usize, want: u16, head: ?Value, vals: anytype) Error!usize {
        const h: usize = @intFromBool(head != null);
        const count: usize = if (want == bytecode.all_results) h + vals.n else want;
        if (dst + count > to.reg_limit) return Error.StackOverflow;
        var k: usize = 0;
        while (k < count) : (k += 1) {
            const v = if (k < h) head.? else if (k - h < vals.n) vals.get(k - h) else Value.nil();
            to.tags[dst + k] = @backingInt(v.tag);
            to.payloads[dst + k] = v.payload.bits;
        }
        return count;
    }

    /// Hand the next instruction an `all_results` span ending at `top`.
    inline fn setPendingTop(self: *Vm, top: usize) void {
        std.debug.assert(!self.reg_top_pending);
        self.reg_top = top;
        self.reg_top_pending = true;
    }

    /// Make suspended coroutine `co` the running context, resumed by the
    /// running one with `args`: its body's arguments the first time, else
    /// the results of the yield it stopped at. Fails, with nothing changed,
    /// when they don't fit its stack.
    fn resumeInto(self: *Vm, co: *coroutine.Thread, args: anytype) Error!void {
        std.debug.assert(co.status == .suspended and co.stack != null);
        if (co.saved.depth == 0) return self.startInto(co, args);
        const n = try writeAcross(&co.saved, co.yield_lo, co.yield_c, null, args);
        self.switchInto(co);
        if (co.yield_c == bytecode.all_results) self.setPendingTop(co.yield_lo + n);
    }

    /// `resumeInto`'s first resume: push the body's frame on the coroutine's
    /// stack. Out of line, once per coroutine, so the hot resume of a
    /// suspended one stays small.
    noinline fn startInto(self: *Vm, co: *coroutine.Thread, args: anytype) Error!void {
        // A native body runs from its own frame (`nativeBodyProto`), which
        // takes the native as its first argument; a fresh closure per
        // coroutine, held only by that frame.
        const native = co.body.heapType() == .native;
        const lead: usize = @intFromBool(native);
        const cl = if (native) try self.heap.newClosure(try self.nativeBodyProto(), 0) else Closure.fromHeader(co.body.asHeap());
        if (lead + args.n + cl.proto.num_registers > co.saved.reg_limit) return Error.StackOverflow;
        // Staged in the coroutine's own scratch, idle until it runs; no
        // safepoint comes before the push roots them.
        const staged = co.saved.boundary_scratch[0 .. lead + args.n];
        if (native) staged[0] = co.body;
        for (staged[lead..], 0..) |*s, i| s.* = args.get(i);
        self.switchInto(co);
        _ = self.bindAndPushClosure(cl, staged) catch unreachable; // fits, checked above
    }

    fn switchInto(self: *Vm, co: *coroutine.Thread) void {
        const r = self.current;
        if (r) |t| {
            t.status = .normal;
            t.reentry_at_resume = self.native_reentry_depth;
        }
        co.resumer = r;
        co.status = .running;
        co.reentry_base = self.native_reentry_depth;
        coroutine.switchTo(self, co);
    }

    /// The running coroutine, resumed by an instruction, stops: at a yield
    /// (`next` = `.suspended`), or for good (`.dead`: it returned or
    /// failed). Its resumer, stopped at the resume, runs again, with the
    /// call's results `head` and `vals` (on the coroutine's stack) written
    /// as the call takes them; a `wrap` function's call takes no `head`.
    /// Fails, with nothing changed, when they don't fit.
    fn returnToResumer(self: *Vm, head: Value, vals: anytype, next: coroutine.Thread.Status) Error!void {
        const co = self.current.?;
        std.debug.assert(!co.sync);
        const n = try writeAcross(coroutine.savedOf(self, co.resumer), co.ret_lo, co.ret_c, if (co.wrapped) null else head, vals);
        self.leaveRunning(next);
        if (co.ret_c == bytecode.all_results) self.setPendingTop(co.ret_lo + n);
    }

    /// Switch from the running coroutine to its resumer, leaving it `next`:
    /// `.suspended`, or `.dead`, which discards its frames (closing their
    /// upvalues) and frees its stack.
    fn leaveRunning(self: *Vm, next: coroutine.Thread.Status) void {
        const co = self.current.?;
        const r = co.resumer;
        if (next == .dead) {
            self.closeUpvaluesFrom(0);
            self.dropRegionActivationsFromDepth(0);
            self.depth = 0;
            self.stack_top = 0;
        }
        co.status = next;
        co.resumer = null;
        co.sync = false;
        co.wrapped = false;
        coroutine.switchTo(self, r);
        if (r) |t| t.status = .running;
        if (next == .dead) co.releaseStack(self.heap);
    }

    /// `catchExec` in a coroutine the dispatch resumed: its own protected
    /// frames, above its body frame, come first; with none it dies, and its
    /// resume returns `false, err`, or its `wrap` function's call raises
    /// `err` again in the resumer. Returns and fails as `catchExec` does.
    noinline fn catchInCoroutine(self: *Vm, e: Error, entry_ctx: ?*coroutine.Thread, stop_depth: u32) Error!void {
        @branchHint(.cold);
        if (self.catchProtected(e, 1) catch |e2| {
            // An `xpcall` handler's or `__close`'s non-catchable fault.
            self.leaveUntil(entry_ctx);
            return e2;
        }) return;
        if (!catchable(e)) {
            self.leaveUntil(entry_ctx);
            return e;
        }
        // The value comes from the faulting frames, still live.
        const raw = self.pending_error orelse self.synthErrorValue(e) catch |e2| {
            self.leaveUntil(entry_ctx);
            return e2;
        };
        self.pending_error = null;
        self.reg_top_pending = false;
        // Doc 76 §6.3: the coroutine's `__close`s run as it dies.
        const closed = self.closeUnwound(0, raw, &.{}, true) catch |e2| {
            self.leaveUntil(entry_ctx);
            return e2;
        };
        const errval = closed orelse raw;
        // What `catchProtected` does: the JIT forgets the raise.
        self.trace.abortRaised();
        self.trace.clearPendingExitAnchor();
        const co = self.current.?;
        co.death = errval;
        if (co.wrapped) {
            self.leaveRunning(.dead);
            // The resumer stopped one past its call of the wrap function;
            // put it back at the call, in flight, as a native that raised
            // leaves it, and raise there.
            const f = &self.frames[self.depth - 1];
            f.pc -= 1;
            f.in_flight = true;
            const raised = self.raiseWrapped(errval);
            if (raised != Error.LuaError) {
                self.leaveUntil(entry_ctx);
                return raised;
            }
            // The coroutine's error, not a new one (doc 86 §5.4).
            if (self.debug) |d| d.markRaiseSeen();
            return self.catchExec(raised, entry_ctx, stop_depth);
        }
        const one = [1]Value{errval};
        self.returnToResumer(Value.boolean(false), SliceSpan{ .s = &one, .n = 1 }, .dead) catch |e2| {
            self.leaveUntil(entry_ctx);
            return e2;
        };
    }

    /// Raise again, from the call of a `coroutine.wrap` function, the error
    /// `errval` that killed its coroutine: as Lua's `auxwrap`, a string
    /// gains the location of that call (when its caller is a Lua function).
    fn raiseWrapped(self: *Vm, errval: Value) Error {
        if (strBytes(errval)) |s| return self.raiseLocatedError(s, 1);
        self.pending_error = errval;
        return Error.LuaError;
    }

    /// Kill the running coroutine and each resumer up to context `ctx`, for
    /// an error that propagates out of the dispatch entered in `ctx`.
    fn leaveUntil(self: *Vm, ctx: ?*coroutine.Thread) void {
        self.pending_error = null;
        self.reg_top_pending = false;
        while (self.current != ctx) self.leaveRunning(.dead);
    }

    /// `coroutine.close` of suspended coroutine `co`: discard its frames,
    /// closing their upvalues, and free its stack. Doc 76 §6.3: its pending
    /// to-be-closed variables close first, on its own stack, as if it ran;
    /// an error one raises becomes `co.death`, which `close` returns.
    pub fn closeCoroutine(self: *Vm, co: *coroutine.Thread) Error!void {
        std.debug.assert(co.status == .suspended);
        if (!holdsTbc(co.saved.frames[0..co.saved.depth])) return self.discardCoroutine(co);
        const r = self.current;
        self.switchInto(co);
        co.death = self.closeUnwound(0, Value.nil(), &.{}, false) catch |e| {
            self.leaveUntil(r);
            return e;
        };
        self.leaveRunning(.dead);
    }

    /// `closeCoroutine` of a coroutine with nothing to close.
    fn discardCoroutine(self: *Vm, co: *coroutine.Thread) void {
        // A cell reads its slot through its lane pointers, wherever the
        // stack is.
        for (co.saved.open_upvalues.items) |ou| ou.cell.closeWith(ou.cell.get());
        co.saved.open_upvalues.clearRetainingCapacity();
        for (co.saved.frames[0..co.saved.depth]) |f| self.trace.dropRegionActivation(f.call_seq);
        co.status = .dead;
        co.releaseStack(self.heap);
    }

    /// The main program's `thread` value, made the first time it is asked
    /// for.
    pub fn mainThread(self: *Vm) Error!*coroutine.Thread {
        if (self.main_thread) |t| return t;
        const t = try coroutine.newMainThread(self.heap);
        self.main_thread = t;
        return t;
    }

    /// Doc 73: `coroutine.resume(co, ...)` called from Zig
    /// (`pcall(coroutine.resume, co)`, a native's callback) rather than by
    /// an instruction. The coroutine runs in a dispatch of its own, on top
    /// of this Zig frame, until it stops; then `out` gets `true` and what it
    /// yielded or returned, or `false` and its error, as many as fit, and
    /// this returns how many it wrote. `args` are resume's own, and `co`
    /// (the first) is suspended.
    pub fn resumeSync(self: *Vm, args: []const Value, out: []Value) Error!usize {
        const co = coroutine.Thread.fromHeader(args[0].asHeap());
        if (try self.runSync(co, args[1..], out, true)) |n| return n;
        const one = [1]Value{co.death.?};
        return writeOut(out, false, SliceSpan{ .s = &one, .n = 1 });
    }

    /// Doc 73: the call of a `coroutine.wrap` function from Zig (`pcall(f)`,
    /// a comparator), with its suspended coroutine: as `resumeSync`, but
    /// `out` gets only what it yielded or returned, and an error that kills
    /// it is raised again here.
    pub fn wrapSync(self: *Vm, args: []const Value, out: []Value) Error!usize {
        const co = coroutine.Thread.fromHeader(self.calledNative().bound[0].asHeap());
        if (try self.runSync(co, args, out, false)) |n| return n;
        // The coroutine's error, not a new one (doc 86 §5.4).
        if (self.debug) |d| d.markRaiseSeen();
        return self.raiseWrapped(co.death.?);
    }

    /// Run suspended coroutine `co` with `args` in a dispatch of its own, on
    /// top of this Zig frame, until it stops. When it yields or returns,
    /// `out` gets `true` (if `head`) and its values, as many as fit, and
    /// this returns how many it wrote; when an error kills it, null, the
    /// error in `co.death`.
    fn runSync(self: *Vm, co: *coroutine.Thread, args: []const Value, out: []Value, head: bool) Error!?usize {
        // The native being called (resume) names fault sites by depth,
        // which means nothing on another stack.
        const saved_native = self.unparked_native;
        self.unparked_native = null;
        defer self.unparked_native = saved_native;
        try self.resumeInto(co, SliceSpan{ .s = args, .n = args.len });
        co.sync = true;
        co.wrapped = !head;
        const stop = self.execLoop(1, co) catch |e| {
            // No protected frame of the coroutine caught it (`execLoop`).
            if (!catchable(e)) {
                self.leaveUntil(co.resumer);
                return e;
            }
            const raw = self.pending_error orelse self.synthErrorValue(e) catch |e2| {
                self.leaveUntil(co.resumer);
                return e2;
            };
            self.pending_error = null;
            self.reg_top_pending = false;
            // Doc 76 §6.3: the coroutine's `__close`s run as it dies.
            const closed = self.closeUnwound(0, raw, &.{}, true) catch |e2| {
                self.leaveUntil(co.resumer);
                return e2;
            };
            co.death = closed orelse raw;
            self.leaveRunning(.dead);
            return null;
        };
        switch (stop) {
            .finished => |fr| {
                // The body frame is popped, its window still on the stack.
                const n = writeOut(out, if (head) true else null, LaneSpan{ .vm = self, .lo = self.frames[0].base + fr.reg, .n = fr.count });
                self.leaveRunning(.dead);
                return n;
            },
            .yielded => {
                const n = writeOut(out, if (head) true else null, LaneSpan{ .vm = self, .lo = co.xfer_lo, .n = co.xfer_n });
                self.leaveRunning(.suspended);
                return n;
            },
            // A suspend waits out a Zig re-entry (`canSuspendHere`), and a
            // resume from Zig runs inside one.
            .suspended => unreachable,
        }
    }

    /// `runSync`'s results: `ok` if there is one, then `vals`, as many as
    /// `out` holds.
    fn writeOut(out: []Value, ok: ?bool, vals: anytype) usize {
        const h: usize = @intFromBool(ok != null);
        if (out.len < h) return 0;
        if (ok) |b| out[0] = Value.boolean(b);
        const n = @min(vals.n, out.len - h);
        for (0..n) |i| out[h + i] = vals.get(i);
        return h + n;
    }

    /// May the dispatch loop run with the off-by-default prologue hooks compiled
    /// out? Only when none is live: no pending suspend cut, no replay line
    /// recording, not mid-trace-recording, and no continuation recording pending
    /// activation. The GC safepoint is *not* gated on here — `.fast` keeps it, so
    /// `gc_stress` stays correct without forcing `.full`. These flags are stable
    /// across an `exec` invocation except `isRecording()` (arms at a back-edge,
    /// caught there) and `pending_exit_anchor` (set on a productive side-exit): a
    /// pending continuation must hold `.full` so the dispatch-prologue activation
    /// hook (`maybeStartContinuation`, `.full`-only) fires when tier-0's
    /// final-iteration deopt-replay reaches the non-header anchor pc. The window is
    /// short — the hook consumes the pending anchor at the very next reach of that
    /// pc — after which `.fast` resumes.
    ///
    /// Doc 60 §5.4: the eleven conditions are packed into `trace.fast_block`, so
    /// this is one 16-bit load and compare. Debug builds check the word
    /// bit-for-bit against `fastBlockReference` on every call.
    inline fn runFastPath(self: *const Vm) bool {
        if (builtin.is_test and self.reference_dispatch) return self.fastBlockReference() == 0;
        if (std.debug.runtime_safety) std.debug.assert(self.trace.fast_block == self.fastBlockReference());
        return self.trace.fast_block == 0;
    }

    /// Doc 63 §5.9: the JIT is suspended, as the dispatch handlers see it.
    /// Suspension is a `fast_block` bit, so a suspended VM always dispatches
    /// `.full`, and in `.fast` this is comptime false: the gates cost the hot
    /// path nothing.
    inline fn jitSuspended(self: *const Vm, comptime mode: ExecMode) bool {
        if (mode == .fast) {
            std.debug.assert(!self.trace.suspended());
            return false;
        }
        return self.trace.suspended();
    }

    /// Doc 60 §5.4: the `fast_block` word recomputed from the eleven fields it
    /// mirrors — the reference the packed word is asserted against.
    pub fn fastBlockReference(self: *const Vm) u16 {
        const FastBit = trace.TraceState.FastBit;
        var w = self.trace.traceFastBits();
        if (self.suspend_ctl != null) w |= FastBit.vm_suspend;
        if (self.record_safepoint_lines) w |= FastBit.vm_safepoint_lines;
        if (self.final_cut != null) w |= FastBit.vm_final_cut;
        return w;
    }

    /// Publish (or, with null, drop) the final cut. Use `retireFinalCut` to
    /// drop it before reusing the stack.
    pub fn setFinalCut(self: *Vm, fc: ?FinalCut) void {
        self.final_cut = fc;
        self.trace.setFastBit(trace.TraceState.FastBit.vm_final_cut, fc != null);
    }

    /// Whether a due suspend may stop at the current safepoint. Not while a
    /// native runs code through a Zig re-entry (doc 68 §8, defer: that Zig
    /// frame could not be resumed), nor while a multret result is pending
    /// (`reg_top_pending`: its producer and consumer are one step). A
    /// coroutine may stop (doc 73): its resumers are stopped at their
    /// resumes, out of flight, and a keyframe carries them all. Not in a
    /// native-body coroutine's frame, `proto` (doc 73): to Lua that is the
    /// native running, with no instructions to step. The replay index
    /// records the same predicate per safepoint, so the steps it offers are
    /// exactly the ones a replay stops at.
    pub inline fn canSuspendHere(self: *const Vm, proto: *const Proto) bool {
        return self.native_reentry_depth == 0 and !self.reg_top_pending and proto.id != coroutine.native_body_proto_id and !proto.system;
    }

    /// Doc 86 §9.6: a keyframe can be taken here. Where a suspend can, and
    /// also inside the outermost host entry (`host_entry`), whose own
    /// reentry a keyframe carries, as long as nothing native runs above it.
    /// A suspend cannot: the entry's Zig frame would have no resume cursor.
    pub inline fn canCaptureHere(self: *const Vm, proto: *const Proto) bool {
        return self.native_reentry_depth == @intFromBool(self.host_entry != null) and !self.reg_top_pending and proto.id != coroutine.native_body_proto_id and !proto.system;
    }

    /// Arm (or, with null, disarm) the mid-execution suspend trigger.
    pub fn setSuspendCtl(self: *Vm, ctl: ?SuspendCtl) void {
        self.suspend_ctl = ctl;
        self.trace.setFastBit(trace.TraceState.FastBit.vm_suspend, ctl != null);
    }

    /// Turn the replay driver's per-safepoint line index on or off.
    pub fn setRecordSafepointLines(self: *Vm, on: bool) void {
        self.record_safepoint_lines = on;
        self.trace.setFastBit(trace.TraceState.FastBit.vm_safepoint_lines, on);
    }

    // ------------------------------------------------------------------------
    // Doc 42: tail-call threaded dispatch — one handler FUNCTION per opcode,
    // dispatched with `@call(.always_tail)` through a per-mode fn-pointer
    // table. Rationale (doc 42 §1–2): each handler is its own symbol, so LLVM
    // lays it out (and allocates registers for it) independently — the
    // interpreter's speed is no longer hostage to basic-block placement of a
    // single ~48KB megafunction re-rolled by every trace-helper edit. This is
    // the real interpreter behind the `dispatch.zig` capability gate ("the toy
    // loop is temporary; the capability is the pillar" — architecture doc 00,
    // principle #4).
    // ------------------------------------------------------------------------

    /// Doc 42 §4.1: everything one `execImpl` invocation threads through its
    /// handler chain, EXCEPT the two hottest data (`pc`, `instr`), which ride
    /// as by-value musttail arguments. Owned by `execImpl`'s frame — the chain
    /// is entered by an ORDINARY call (never a musttail from `execImpl`), so a
    /// pointer to this state can never outlive the frame it lives on. Handlers
    /// and the dispatch helper musttail among themselves; any exit event
    /// returns through the whole chain in one `ret`.
    const ExecState = struct {
        vm: *Vm,
        /// Hot top-frame state, re-derived by `reloadTopFrame` after every
        /// real push/pop (`.call` Lua entry, `.ret`).
        frame: *CallFrame,
        closure: *const Closure,
        proto: *const Proto,
        /// Doc 20: dispatch fetches from the VM-local copy-on-patch image when
        /// one exists (canonical `proto.code` otherwise — the empty-map
        /// early-out makes that one counter load). `code_gen` memoizes the
        /// image generation; the patched-entry and back-edge sites re-resolve
        /// when it moves (§R2-1).
        code: []const Instr,
        code_gen: u64,
        base: usize,
        regs: RegWindow,
        stop_depth: u32,
        /// Exit payload: written by the `.ret`/`.halt` handler before it
        /// returns `.finished` (the only `HandlerResult` carrying a payload).
        step: ExecStep,
        /// Doc 42 §4.3: the parked error. A musttail chain cannot thread an
        /// error-union return (§3.1: sret breaks musttail — verified compile
        /// error), so every error edge in a handler parks here and returns
        /// `.err`; `execImpl` re-raises it at the chain boundary, which keeps
        /// `execWith`'s errdefers and every enclosing pcall byte-identical.
        /// Initialized `null` on EVERY entry.
        err: ?Error,
        /// What `opEntry` does in place of the native call, set by
        /// `nativeFailed` just before it tail-calls it. One entry handler
        /// with the kind here, rather than one per kind, keeps the native
        /// call's error edge to a single tail call (two cost every native
        /// call ~4 instructions in its register allocation).
        entry: EntryKind = undefined,
        /// Doc 73: the context this dispatch was entered in (`Vm.current`
        /// then, null for the main stack) and its stop depth. A coroutine it
        /// resumes runs with `stop_depth` 1, its body frame; `stopFor` gives
        /// the running context's.
        entry_ctx: ?*coroutine.Thread,
        entry_stop: u32,
    };

    /// The stop depth of the context running now, in a dispatch entered in
    /// `entry_ctx` with stop depth `entry_stop`.
    inline fn stopFor(vm: *const Vm, entry_ctx: ?*coroutine.Thread, entry_stop: u32) u32 {
        return if (vm.current == entry_ctx) entry_stop else 1;
    }

    /// Doc 42 §4.1: register-sized handler return. A handler that continues
    /// execution never returns — it tail-jumps to the next dispatch; only exit
    /// events return, and they return through the whole musttail chain in one
    /// `ret` to `execImpl`.
    const HandlerResult = enum(u8) { finished, suspended, switch_mode, err, yielded };

    /// The uniform musttail signature. Every handler, the dispatch helper, and
    /// the back-edge trampoline share it EXACTLY, so every hop in the chain is
    /// a guaranteed tail call (`dispatch.zig` is the permanent capability gate
    /// for the mechanism; `interp_dispatch_test.zig` T-6 gates the real
    /// handlers).
    const HandlerFn = fn (st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult;

    const op_count = @typeInfo(bytecode.OpCode).@"enum".field_names.len;

    /// Doc 42 §4.3: park-and-return — the mechanical translation of every
    /// error edge that used to `try`/`return err` out of an opcode arm. The
    /// happy path pays nothing (no error-union ABI on the tail chain at all);
    /// the error path pays one store+branch and is already the slow path.
    inline fn parkErr(st: *ExecState, e: Error) HandlerResult {
        st.err = e;
        return .err;
    }

    /// Doc 42 §4.4: re-derive the hot top-frame state after a REAL push/pop
    /// (`.call` Lua entry, `.ret`) — the old explicit reload blocks, verbatim,
    /// including `setRegionContext`. The surrounding boundary ORDER
    /// (callee-window init without safepoint → park caller pc → push → reload;
    /// close upvalues → copy results while the callee window is rooted → pop →
    /// reload → shrink `stack_top`) is owned by the call/ret handlers, not by
    /// this helper. Trace/deopt resumes must NOT use this — they re-resolve
    /// nothing (no `codeFor`, no `setRegionContext`; adding those would change
    /// observer behavior and cost on productive resumes) and just
    /// tail-dispatch at the new pc.
    /// Doc 44 D9 (S4): resolve `proto`'s current doc-20 fetch image through
    /// the frame's cache — the `codeFor` hash is paid once per (frame, image
    /// generation), not on every push/pop boundary crossing. The cache is
    /// implicitly keyed by the frame's closure (immutable for a live frame);
    /// push-time defaults invalidate on slot reuse.
    inline fn cachedCodeFor(self: *Vm, frame: *CallFrame, proto: *const Proto) []const Instr {
        std.debug.assert(frame.closure.proto == proto);
        const gen = self.trace.registry.entry_registry.image_gen;
        // Doc 54 P0: a sentinel-gen frame is INVALID, never "cached at gen
        // maxInt"; `bumpImageGen` keeps `image_gen` off the sentinel, so a
        // match is a fill.
        if (frame.code_cache_gen == gen) return frame.code_cache;
        const img = self.trace.codeFor(proto);
        frame.code_cache = img;
        frame.code_cache_gen = gen;
        return img;
    }

    /// `cl`'s doc-20 fetch image through the closure's memo
    /// (`Closure.code_memo`): the `codeFor` hash is paid once per (closure,
    /// image generation), not on every call. With no image at all (no trace
    /// patched yet, or no JIT) the canonical code is the answer and the memo
    /// is not consulted, which is cheaper than its check. An image keeps its
    /// address until `dropEntryPatchState` frees it, and that, a new image and
    /// every patch install bump `image_gen` (never onto the memo's
    /// `code_memo_none`, `bumpImageGen`), so a memo of the live generation is
    /// the image.
    ///
    /// The fill is cold, and a tier-0 call with no image costs what it did
    /// before the memo (fib). A `noinline` fill or image path cost such a
    /// call 2–8 instructions (register allocation in `enterCallee`).
    inline fn closureCode(self: *Vm, cl: *const Closure, cp: *const Proto) []const Instr {
        comptime std.debug.assert(Closure.code_memo_none == CODE_CACHE_GEN_INVALID);
        std.debug.assert(cl.proto == cp);
        const reg = &self.trace.registry.entry_registry;
        if (reg.code_images.count() == 0) return cp.code;
        const gen = reg.image_gen;
        if (cl.code_memo_gen == gen) return cl.code_memo[0..cp.code.len];
        return fillMemo(reg, cl, cp, gen);
    }

    inline fn fillMemo(reg: *const @import("trace_entry_registry.zig").EntryRegistry, cl: *const Closure, cp: *const Proto, gen: u64) []const Instr {
        @branchHint(.cold);
        const img = reg.codeFor(cp);
        // A memo, not closure state: the closure's identity and what it
        // runs are unchanged.
        const m = @constCast(cl);
        m.code_memo = img.ptr;
        m.code_memo_gen = gen;
        return img;
    }

    /// Re-resolve `st`'s fetch image if its generation moved, for the frame
    /// `st` points at: a drain or an entry can install a patch or clone the
    /// proto's image.
    inline fn refreshCode(self: *Vm, st: *ExecState) void {
        const gen = self.trace.registry.entry_registry.image_gen;
        if (gen == st.code_gen) return;
        st.code = self.cachedCodeFor(st.frame, st.proto);
        st.code_gen = gen;
    }

    /// `refreshCode` after a trace entry that returned `directive`. When the
    /// run moved frames, `st` is stale until the directive's
    /// `reloadTopFrame`, which resolves the image itself: `st.frame` may be
    /// a slot of `frames` that now holds a different frame, and refreshing
    /// here would cache `st.proto`'s code in it as current.
    inline fn refreshCodeAfter(self: *Vm, st: *ExecState, directive: *const EntryDirective) void {
        if (self.trace.registry.entry_registry.image_gen == st.code_gen or directive.movedFrames()) return;
        self.refreshCode(st);
    }

    inline fn reloadTopFrame(st: *ExecState) void {
        const vm = st.vm;
        const frame = &vm.frames[vm.depth - 1];
        const cl = frame.closure;
        _ = loadFrame(st, vm, vm.depth, frame, cl, frame.base, vm.cachedCodeFor(frame, cl.proto));
    }

    /// Point `st` at `frame`, the top frame at `depth`, whose closure and
    /// base the caller passes from registers: a push (`enterCallee`) or a pop
    /// (`opRet`) has them already, and reading them back through
    /// `vm.frames`, behind the stores to `st`, cost each crossing a reload
    /// chain (doc 69 P3). `code` is the closure's doc-20 image at the
    /// current generation. Returns the frame's register window, which the
    /// caller dispatches on (`dispatchTailFrom`) rather than reading it back.
    inline fn loadFrame(st: *ExecState, vm: *Vm, depth: u32, frame: *CallFrame, cl: *const Closure, base: usize, code: []const Instr) RegWindow {
        const proto = cl.proto;
        st.frame = frame;
        st.closure = cl;
        st.proto = proto;
        st.code = code;
        st.code_gen = vm.trace.registry.entry_registry.image_gen;
        st.base = base;
        const regs = vm.frameWindow(base, proto.num_registers);
        st.regs = regs;
        vm.trace.setRegionContext(depth, frame.call_seq);
        vm.syncRegionCallerContext();
        return regs;
    }

    /// The per-mode handler tables, comptime-built from `handlerFor`. Two
    /// instantiations so the `.full`-only prologue hooks compile out of the
    /// `.fast` handlers exactly as the old `nextOp` instantiations did.
    /// `bytecode.zig`'s comptime density assert is what makes the bare
    /// `[@intFromEnum(op)]` indexing total and correct.
    const handler_table_fast = buildHandlerTable(.fast);
    const handler_table_full = buildHandlerTable(.full);

    fn buildHandlerTable(comptime mode: ExecMode) [op_count]*const HandlerFn {
        @setEvalBranchQuota(10_000);
        var t: [op_count]*const HandlerFn = undefined;
        inline for (@typeInfo(bytecode.OpCode).@"enum".field_names, 0..) |name, i| {
            t[i] = handlerFor(mode, @field(bytecode.OpCode, name));
        }
        return t;
    }

    inline fn handlerTable(comptime mode: ExecMode) *const [op_count]*const HandlerFn {
        return if (mode == .fast) &handler_table_fast else &handler_table_full;
    }

    /// The per-mode slow-handler tables (doc 62 §4.3, follow-up): for an op
    /// whose fast path calls nothing, the handler that does the rest. A
    /// fast handler leaves through `slowTail`, a tail jump through this
    /// table indexed by the instruction's own opcode. That index is a
    /// runtime value, so LLVM cannot fold the jump into a direct call and
    /// inline the slow handler back, whose calls would make every fast hit
    /// save and restore five callee-saved registers. Ops without a split
    /// map to `noSlowPath`.
    const slow_table_fast = buildSlowTable(.fast);
    const slow_table_full = buildSlowTable(.full);

    fn buildSlowTable(comptime mode: ExecMode) [op_count]*const HandlerFn {
        var t: [op_count]*const HandlerFn = undefined;
        for (&t) |*h| h.* = noSlowPath;
        t[@backingInt(bytecode.OpCode.get_global)] = opGetGlobalSlow(mode);
        t[@backingInt(bytecode.OpCode.get_index)] = opGetIndexSlow(mode);
        t[@backingInt(bytecode.OpCode.set_index)] = opSetIndexSlow(mode);
        t[@backingInt(bytecode.OpCode.get_field)] = opGetFieldSlow(mode);
        t[@backingInt(bytecode.OpCode.set_field)] = opSetFieldSlow(mode);
        inline for (.{ .idiv, .mod, .idiv_rk, .mod_rk, .idiv_kr, .mod_kr }) |op| t[@backingInt(@as(bytecode.OpCode, op))] = opModIdivSlow(mode, op);
        inline for (.{ .eq, .ne }) |op| t[@backingInt(@as(bytecode.OpCode, op))] = opEqNeSlow(mode, op);
        inline for (.{ .eq_n, .ne_n }) |op| t[@backingInt(@as(bytecode.OpCode, op))] = opEqNSlow(mode, op);
        inline for (.{ .lt, .le, .gt, .ge }) |op| t[@backingInt(@as(bytecode.OpCode, op))] = opCompareSlow(mode, op);
        inline for (.{ .jlt, .jle, .jgt, .jge, .jlt_k, .jle_k, .jgt_k, .jge_k }) |op| t[@backingInt(@as(bytecode.OpCode, op))] = opJOrderSlow(mode, op);
        inline for (.{ .jeq, .jeq_n }) |op| t[@backingInt(@as(bytecode.OpCode, op))] = opJEqSlow(mode, op);
        t[@backingInt(bytecode.OpCode.itern)] = opIternSlow(mode);
        inline for (.{ .add, .sub, .mul, .div, .add_rk, .sub_rk, .mul_rk, .div_rk, .add_kr, .sub_kr, .mul_kr, .div_kr }) |op| t[@backingInt(@as(bytecode.OpCode, op))] = opArithMeta(mode, op);
        t[@backingInt(bytecode.OpCode.for_loop)] = opForLoopSlow(mode);
        inline for (.{ .band, .bor, .bxor, .shl, .shr, .sar, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk }) |op| t[@backingInt(@as(bytecode.OpCode, op))] = opArithMeta(mode, op);
        inline for (.{ .neg, .bnot }) |op| t[@backingInt(@as(bytecode.OpCode, op))] = opUnArithSlow(mode, op);
        t[@backingInt(bytecode.OpCode.len)] = opLenSlow(mode);
        return t;
    }

    /// A slow handler's cold continuation, or a fast handler's second exit
    /// (`set_index`'s append lane, `new_table`'s sized one): a second per-op table, read with the
    /// instruction's runtime opcode (like `slowTail`), so LLVM can't inline
    /// the continuation back into the handler that leaves for it, where its
    /// register pressure would land on that handler's hot path.
    const cold_table_fast = buildColdTable(.fast);
    const cold_table_full = buildColdTable(.full);

    fn buildColdTable(comptime mode: ExecMode) [op_count]*const HandlerFn {
        var t: [op_count]*const HandlerFn = undefined;
        for (&t) |*h| h.* = noSlowPath;
        t[@backingInt(bytecode.OpCode.itern)] = opIternCall(mode);
        t[@backingInt(bytecode.OpCode.set_index)] = opSetIndexAppend(mode);
        t[@backingInt(bytecode.OpCode.new_table)] = opNewTableSized(mode);
        t[@backingInt(bytecode.OpCode.ret)] = opCoroutineReturn(mode);
        // `ret_close` tail-calls `opRet` with its own instruction.
        t[@backingInt(bytecode.OpCode.ret_close)] = opCoroutineReturn(mode);
        t[@backingInt(bytecode.OpCode.halt)] = opCoroutineReturn(mode);
        return t;
    }

    inline fn coldTail(comptime mode: ExecMode, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
        const table_ = if (mode == .fast) &cold_table_fast else &cold_table_full;
        return @call(.always_tail, table_[@backingInt(instr.op)], .{ st, pc, instr, vm, tags, payloads });
    }

    /// `itern`'s lanes for a native iterator other than `next`, indexed by
    /// its `IternLane` byte. That load replaces `coldTail`'s opcode load, so
    /// a lane costs other iterators nothing, and the runtime index keeps
    /// LLVM from inlining a lane into `opItern`.
    const itern_lanes_fast = buildIternLanes(.fast);
    const itern_lanes_full = buildIternLanes(.full);

    fn buildIternLanes(comptime mode: ExecMode) [@typeInfo(function.IternLane).@"enum".field_names.len]*const HandlerFn {
        return .{ opIternCall(mode), opIternInext(mode) };
    }

    inline fn iternLaneTail(comptime mode: ExecMode, lane: function.IternLane, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
        const table_ = if (mode == .fast) &itern_lanes_fast else &itern_lanes_full;
        return @call(.always_tail, table_[@backingInt(lane)], .{ st, pc, instr, vm, tags, payloads });
    }

    /// Where `set_index`'s append lane sends a store that is not an append:
    /// the seed lane when the table has no array storage yet, else the slow
    /// handler. The runtime index keeps LLVM from inlining the seed, whose
    /// allocator call would make every append save registers, as `itern`'s
    /// lane byte does.
    const set_index_seed_fast = [2]*const HandlerFn{ opSetIndexSlow(.fast), opSetIndexSeed(.fast) };
    const set_index_seed_full = [2]*const HandlerFn{ opSetIndexSlow(.full), opSetIndexSeed(.full) };

    inline fn setIndexSeedTail(comptime mode: ExecMode, fresh: bool, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
        const table_ = if (mode == .fast) &set_index_seed_fast else &set_index_seed_full;
        return @call(.always_tail, table_[@intFromBool(fresh)], .{ st, pc, instr, vm, tags, payloads });
    }

    fn noSlowPath(_: *ExecState, _: usize, instr: *const Instr, _: *Vm, _: [*]u8, _: [*]u64) HandlerResult {
        std.debug.panic("no slow handler for {s}", .{@tagName(instr.op)});
    }

    /// Leave a fast handler for its op's slow handler (`buildSlowTable`),
    /// with the handler's own arguments: the slow handler runs the
    /// instruction from the start.
    inline fn slowTail(comptime mode: ExecMode, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
        const table_ = if (mode == .fast) &slow_table_fast else &slow_table_full;
        return @call(.always_tail, table_[@backingInt(instr.op)], .{ st, pc, instr, vm, tags, payloads });
    }

    /// Doc 42 §4.2: the dispatch tail — the complete per-instruction prologue
    /// followed by the table jump, `inline` so it expands INTO every handler
    /// tail and the `@call(.always_tail)` at its end jumps handler→handler
    /// directly (true direct threading: each handler carries its own copy of
    /// the prologue and its own indirect-jump site, exactly as the old 61
    /// `nextOp` thread sites did — a first cut through a shared non-inline
    /// dispatch function measured +37.7% on pi_leibniz tier-0 from the
    /// per-instruction call frame it added). Runs **between every pair of
    /// instructions in both modes**, so GC timing, `safepoint_seq` counting,
    /// suspend points, replay-line recording, and the trace recording mirror
    /// stay byte-identical to the old `nextOp` prologue. The numbered step
    /// order below is the determinism contract (doc 42 §4.2 — normative; do
    /// not reorder).
    /// `&instr[1]` — the next-instruction pointer for a straight-line fall
    /// through. Zig single-item pointers have no arithmetic, so bounce
    /// through a many-item pointer.
    inline fn instrNext(instr: *const Instr) *const Instr {
        const many: [*]const Instr = @ptrCast(instr);
        return &many[1];
    }

    /// General dispatch: `pc` is an arbitrary target (jump, frame reload,
    /// chain entry), so derive the fetch pointer from the cached image.
    /// Dispatch at the pc a trace completion hands back to tier-0. A
    /// `call_interp` terminal files a continuation anchor
    /// (`noteHostCallTerminal`) that only a `.full` prologue can arm, so
    /// `.fast` parks and flips first.
    inline fn resumeTier0(comptime mode: ExecMode, st: *ExecState, pc: usize, vm: *Vm) HandlerResult {
        if (mode == .fast and vm.trace.pending_ret_anchor != null) {
            st.frame.pc = pc;
            return .switch_mode;
        }
        return dispatchTail(mode, st, pc, vm);
    }

    /// Doc 77 §8: a `return_closed_interp` completion. The trace ran the
    /// closes of the `ret_close` at `pc` (a fixed result count), so tier 0
    /// performs only its return, as `closeStep` does once its last close
    /// returns: no second prologue, since a park at `pc` would re-dispatch
    /// the `ret_close` and run its closes again. The instruction comes from
    /// the proto's code: the per-VM image may hold a continuation patch at
    /// `pc`.
    inline fn resumeClosedRet(comptime mode: ExecMode, st: *ExecState, pc: usize, vm: *Vm) HandlerResult {
        const ins = &st.proto.code[pc];
        if (std.debug.runtime_safety) {
            std.debug.assert(ins.op == .ret_close and ins.b != bytecode.all_results);
            std.debug.assert(vm.trace.pending_ret_anchor == null);
        }
        st.frame.pc = pc + 1;
        vm.stack_top = st.base + st.regs.n;
        return @call(.always_tail, opRet(mode), .{ st, pc + 1, ins, vm, st.regs.tags, st.regs.payloads });
    }

    inline fn dispatchTail(comptime mode: ExecMode, st: *ExecState, pc: usize, vm: *Vm) HandlerResult {
        // Lanes re-derived from `st.regs` — the authoritative window for an
        // arbitrary target (post-reload, post-epilogue); identical reads to
        // the pre-widening general path.
        return dispatchTailFrom(mode, st, pc, &st.code[pc], vm, st.regs.tags, st.regs.payloads);
    }

    /// Dispatch with a caller-supplied fetch pointer (`iptr == &st.code[pc]`).
    /// Straight-line handlers pass `instrNext(instr)` — the identity
    /// `instr == &st.code[pc - 1]` holds at every handler entry, so
    /// `instr + 1 == &st.code[pc]` against the SAME cached image (identical
    /// staleness semantics to the general path; no new hazard). What it buys:
    /// the opcode-load address is ready at handler ENTRY instead of behind an
    /// `st.code` load, shortening the dependency chain into the indirect
    /// table jump — the chain the megafunction never paid because it kept
    /// `code` in a register.
    inline fn dispatchTailFrom(comptime mode: ExecMode, st: *ExecState, pc: usize, iptr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
        const self = vm;
        // (1) GC safepoint — every live value is rooted here, the
        // collection is non-moving, and it is suppressed while a
        // multret result set is pending.
        //
        // Hot-path shape (doc 42 §4.2 amendment): the `.fast` prologue must
        // stay CALL-FREE — a callable site anywhere in a handler forces
        // callee-saved spills (push/pop ×5, measured) on EVERY hop, even when
        // the call never runs, because LLVM's shrink-wrapping cannot sink
        // them past the tail jump. The two calls this prologue can make —
        // `collect` here and the region observer's slow path in step (5) —
        // are outlined as handler-shaped trampolines the dispatch musttails
        // INTO; each does its call and re-enters the remaining prologue, so
        // the §4.2 step order is preserved exactly and the hot handlers stay
        // frameless.
        //
        // The hot test is the heap's `gc_headroom` countdown alone; the
        // pending-multret conjunct is the rare case, so it is checked in the
        // trampoline, which then skips the collection — the same verdict at
        // every boundary as testing both here.
        if (self.heap.shouldCollect())
            return @call(.always_tail, gcTrampoline(mode), .{ st, pc, iptr, vm, tags, payloads });
        return dispatchPostGc(mode, st, pc, iptr, vm, tags, payloads);
    }

    /// Cold half of prologue step (1): run the collection, then re-enter the
    /// prologue at step (2). Handler-shaped so the hot path can musttail here
    /// instead of calling — see the shape note in `dispatchTail`.
    fn gcTrampoline(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                // `.cold` (not `noinline` — that would change the fn TYPE and
                // break the musttail type match) is what actually keeps this
                // outlined: without it LLVM inlines the trampoline back into
                // every handler and the spills return.
                @branchHint(.cold);
                // `instr` carries the fetch pointer (`&st.code[pc]`) through
                // the trampoline. It survives `collect()`: the collector is
                // non-moving and never swaps the cached code image.
                // Doc 61 §4.1: publish the innermost frame's true next pc
                // before collecting (step 6 would store the same value just
                // after), so the collector reads `frame.pc` for every frame.
                // Ctrl-C shares the gate (`Heap.requestInterrupt` zeroes
                // `gc_headroom`): serve it before any collection.
                if (vm.heap.interruptPending()) {
                    st.frame.pc = pc;
                    return parkErr(st, Error.Interrupted);
                }
                if (!vm.reg_top_pending) {
                    st.frame.pc = pc;
                    vm.collect();
                }
                return dispatchPostGc(mode, st, pc, instr, vm, tags, payloads);
            }
        }.h;
    }

    /// Prologue steps (2)–(5 hot half); step (5)'s slow observer call exits
    /// via `regionTrampoline`.
    inline fn dispatchPostGc(comptime mode: ExecMode, st: *ExecState, pc: usize, iptr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
        const self = vm;
        // (2) Free-running safepoint counter — must advance every
        // instruction in both modes so replay cuts land identically
        // (keyframeser reads it as the total).
        self.safepoint_seq += 1;

        // (3) Replay line-index recorder — `.full` only (compiled out
        // in `.fast`). A failed append parks-and-returns leaving
        // exactly the old partial state: `safepoint_seq` already
        // incremented, nothing after this step run (§4.2).
        // An activation's instructions are not steps of the program
        // (`opNativeAct` takes their count back), so they are not indexed.
        if (mode == .full and self.record_safepoint_lines and native_act.kindOf(st.proto) == null) {
            const proto = st.proto;
            const sp_line: u32 = if (pc < proto.spans.len) proto.spans[pc].line else 0;
            const limit: usize = if (self.suspend_ctl) |sc| sc.index_limit else std.math.maxInt(usize);
            if (self.safepoint_lines.items.len < limit) {
                self.safepoint_lines.append(self.gpa, .{
                    .proto_id = proto.id,
                    .line = sp_line,
                    .stoppable = self.canSuspendHere(proto),
                }) catch |e| {
                    // Park at the instruction about to run, as step (4)
                    // does: step (6) has not stored it yet.
                    st.frame.pc = pc;
                    return parkErr(st, e);
                };
            }
        }

        // (4) Mid-execution suspend point — an instruction boundary,
        // BEFORE the fetch and all recording hooks. `.full` only.
        // Doc 68 §8, defer: while a native runs code through a Zig re-entry
        // (`callValue`, `runPushedFrame`), that Zig frame could not be
        // resumed, so a due suspend waits for the first boundary after the
        // re-entry returns. This is what makes the nested `.suspended`
        // arms unreachable.
        if (mode == .full) {
            if (self.suspend_ctl) |sc| {
                const effect_cut_reached = if (sc.after_committed_effects) |n|
                    self.committed_effect_seq >= n
                else
                    true;
                if (self.canSuspendHere(st.proto) and effect_cut_reached and
                    self.safepoint_seq >= sc.after_safepoints and self.depth >= sc.min_depth)
                {
                    std.debug.assert(self.pending_error == null);
                    st.frame.pc = pc;
                    self.resume_at = .{ .call_seq = st.frame.call_seq, .pc = pc };
                    return .suspended;
                }
            }
        }

        // (4b) Doc 86 §5.1: a debug session's check, after the suspend point
        // so a capture never sees a stop half-taken. `.full` only: a session
        // holds the JIT suspended, which keeps every dispatch `.full`, and in
        // `.fast` this folds away.
        if (mode == .full) {
            if (self.debug) |d| {
                // Before the check, which judges this prologue by the one
                // before it: a keyframe it captures resumes after here.
                const last = st.frame.visit_pc;
                st.frame.visit_pc = @intCast(pc);
                if (self.safepoint_seq >= d.next_event_step or d.flags.load(.monotonic) != 0) {
                    st.frame.pc = pc;
                    d.check(d.ctx, self, st.proto, pc, last) catch |e| return parkErr(st, e);
                }
            }
        }

        // (5) A-iv logical-region departure observer. The empty-map
        // common path does not call into the observer and cannot
        // allocate; activation context is refreshed only on frame
        // reload (`execImpl`/push/pop), not per instruction. The
        // empty-map test stays FIRST and stays the only unconditional
        // work: probing the hot cache ahead of it would touch a second
        // `TraceState` line on every instruction of every region-free
        // program, which measured +11% on scimark-sor tier-0.
        //
        // The WHOLE probe — `observeFast` inline verdict included —
        // lives behind the trampoline: inlined here, its bit-test
        // machinery needs enough temporaries that LLVM allocates
        // callee-saved registers (push/pop ×3, measured on the
        // widened ABI) in EVERY fast handler, taxing every hop of
        // every region-free program for state only region profiling
        // touches. Behind the musttail the hot prologue keeps only
        // this one counter test, and a regions-live program pays one
        // extra tail jump per instruction — still call-frame-free
        // (A-vii-e.2's point), just one hop farther out of line.
        return dispatchObserve(mode, st, pc, iptr, vm, tags, payloads);
    }

    /// Prologue step (5), the region observer's hot test, and on.
    inline fn dispatchObserve(comptime mode: ExecMode, st: *ExecState, pc: usize, iptr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
        if (vm.trace.regionProfitCount() != 0)
            return @call(.always_tail, regionTrampoline(mode), .{ st, pc, iptr, vm, tags, payloads });
        return dispatchPostObserve(mode, st, pc, iptr, vm, tags, payloads);
    }

    /// Out-of-line prologue step (5) for regions-live programs: the
    /// A-vii-e.2 inline verdict, falling through to the real observer only
    /// when the hot cache cannot answer, then re-enter the prologue at
    /// step (6).
    fn regionTrampoline(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                @branchHint(.cold); // keep outlined — see gcTrampoline's note
                // `instr` carries the fetch pointer, as in `gcTrampoline`.
                if (!vm.trace.observeFast(st.proto.id, @intCast(pc), vm.depth, st.frame.call_seq))
                    vm.trace.observeRegionProgramPoint(st.proto.id, @intCast(pc), vm.depth, st.frame.call_seq);
                return dispatchPostObserve(mode, st, pc, instr, vm, tags, payloads);
            }
        }.h;
    }

    /// Prologue steps (6)–(11) + the table jump into the next handler.
    inline fn dispatchPostObserve(comptime mode: ExecMode, st: *ExecState, pc: usize, iptr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
        const self = vm;
        const cur = pc;
        // (6) Keep the faulting location recoverable (see the old
        // loop's note): `frame.pc` points at the instruction about to
        // execute.
        st.frame.pc = cur;
        // (7) The handler receives `cur + 1` as its `pc` (one past itself
        // — `cur_pc` is derivable as `pc - 1`). `iptr.*` is read where it is
        // used, not copied here: steps (8)–(11) can commit a trace, whose
        // drain (`drainEntryPatchWork`) restores or patches this very
        // element. A handler picked by the old opcode would read the new
        // instruction's operands.
        // Doc 63 §5.9: while the JIT is suspended, steps (8)–(11) neither
        // close, start nor feed a recording, and leave every pending anchor
        // for the code that set it.
        const jit_live = mode == .full and !self.jitSuspended(mode);

        // (8) A recording is one CFG cycle, not necessarily one
        // syntactic back-edge. Close before mirroring when forward
        // flow re-enters its anchor (nested loops can do this after an
        // enclosing back-edge). The ordinary matching back-edge
        // already closed in `onBackEdge`, making this a cheap no-op.
        if (jit_live and self.trace.isRecording())
            self.trace.maybeCloseAtAnchor(st.proto, @intCast(cur), st.regs);
        // (9) Nested-loop continuation (Phase 1): a continuation
        // recording armed by a hot inner loop-done exit, or (doc 56) by
        // a wanted exit-side exit materialized at its resume pc, begins
        // at its (non-header) anchor pc, which tier-0 reaches here — *before*
        // the mirror below, so the anchor instruction is recorded as
        // the trace's first op (exactly as a root trace's anchor is).
        // A cheap optional-null read when nothing is pending.
        if (jit_live and self.trace.pending_exit_anchor != null) {
            self.trace.maybeStartContinuationWithSeq(st.proto, @intCast(cur), st.frame.call_seq);
        }
        // (10) Coherent-state chaining (doc 16, Phase 2): a prime
        // side-trace armed on a productive branch-guard exit begins at
        // the failed trace's own coherent anchor (the outer header),
        // which tier-0 reaches here with registers already coherent —
        // no deopt-replay needed. Same `.full`-only, before-the-mirror
        // placement so the anchor instruction is the recording's
        // first op.
        if (jit_live and self.trace.pending_replay_anchor != null) {
            self.trace.maybeStartReplaySide(st.proto, @intCast(cur));
        }
        // (10b) Function-head anchor (doc 44 P0): a hot call flagged in
        // `opCall` arms a `.head` recording the moment the prologue reaches
        // the callee's pc 0. Same `.full`-only, before-the-mirror placement
        // as (9)/(10) so pc 0's instruction is the recording's first op.
        // `maybeStartHead` consumes-or-discards the pending unconditionally
        // (`call_seq`-pinned), so a stale pending self-cleans right here.
        if (jit_live and self.trace.pending_call_anchor != null) {
            _ = self.trace.maybeStartHead(st.proto, @intCast(cur), st.base, st.frame.call_seq);
        }
        // (10c) Continuation anchor (doc 44 D12b): a hot post-call resume pc
        // flagged in `opRet` arms a `.cont` recording the moment the prologue
        // reaches the caller's frozen cursor. Same `.full`-only,
        // before-the-mirror placement and consume-or-discard self-cleaning
        // as (10b).
        if (jit_live and self.trace.pending_ret_anchor != null) {
            _ = self.trace.maybeStartCont(st.proto, @intCast(cur), st.base, st.frame.call_seq);
        }
        // (10d) Frame-link arm requests (doc 44 D12c): the entry they wait
        // for is the instruction the native frame motion resumed at. Past
        // it, they are dropped.
        if (jit_live and (self.trace.pending_ret_cont_arm != null or self.trace.pending_call_head_arm != null)) {
            self.trace.dropUnmetFrameArms(@intCast(cur), st.frame.call_seq);
        }
        // (11) Recording mirror — `.full` only. Mirrors this
        // instruction (and its observed operand types) into the trace
        // IR *before* tier-0 executes it.
        if (jit_live and self.trace.isRecording()) {
            // Doc 20 §R1-3: the mirror always records the CANONICAL
            // instruction. `iptr` is into the fetch `code` slice, which
            // may be a patched image — a recording crossing a patched
            // pc (a sibling loop of the one being recorded) must see
            // the virgin back-edge (`.for_loop`, `.tfor_loop`, or — doc
            // 58 — the `.loop` marker) and virgin shape checks,
            // byte-identical with or without the patch. `proto.code` is
            // canonical by construction (§R1).
            const mi = recordingMirrorInstr(st.proto, cur, iptr.*);
            const resolved: Value = switch (mi.op) {
                .get_upval => st.closure.upvalues[mi.b].get(),
                .get_global => self.globals.get(st.proto.constants[mi.b]),
                else => Value.nil(),
            };
            // Doc 43 §3.1 (P0a): supply an OPEN get_upval cell's backing slab
            // index only when the cell belongs to the executing thread's stack
            // (`cell.owner == running`), so an open cell on another coroutine's
            // stack is treated as non-local and takes the snapshot/uvload path
            // instead of colliding with slots of the running stack.
            self.trace.rec_upval_open = switch (mi.op) {
                .get_upval => blk: {
                    const cell = st.closure.upvalues[mi.b];
                    const running: ?*object.GcHeader = if (self.current) |t| &t.header else null;
                    break :blk switch (cell.loc) {
                        .open => |idx| if (cell.owner == running) idx else null,
                        .closed => null,
                    };
                },
                else => null,
            };
            // Doc 43 P5: supply the resolved `*Upvalue` cell for both upvalue
            // ops — `st.closure` is the EXECUTING frame's closure, so this is
            // correct at any inline depth the recorder mirrors. The recorder
            // keys closed-cell alias classes on the cell's address.
            self.trace.rec_upval_cell = switch (mi.op) {
                .get_upval, .set_upval => st.closure.upvalues[mi.b],
                else => null,
            };
            // Refresh the recorder's read-only heap channel (doc 23
            // D2) — the same supply-per-call pattern as `resolved`, so
            // the recorder never holds a `*Heap` it wasn't just handed
            // by its driver.
            self.trace.rec_heap = self.heap;
            self.trace.rec_ret_has_open_upvals = (mi.op == .ret or mi.op == .ret_close) and self.open_upvalue_ceiling > st.base;
            self.trace.recordInstr(mi, st.regs, st.proto, @intCast(cur + 1), resolved);
        }
        // The instruction rides as a POINTER into the fetch image, not
        // by value: a by-value 12-byte `Instr`
        // lowers to a byval STACK argument on wasm32, and wasm tail
        // calls reject stack arguments outright ("does not support
        // tail calling with stack arguments") — found by the T-7 wasm
        // build, doc 42 §4.1 amendment. `*const Instr` is
        // register-sized on every target; the pointee is the code
        // image element just fetched (same hot cache line).
        return @call(.always_tail, handlerTable(mode)[@backingInt(iptr.op)], .{ st, cur + 1, iptr, vm, tags, payloads });
    }

    /// Doc 42 §4.1: the ORDINARY (non-musttail) entry into the handler chain.
    /// A real `noinline` function with the uniform handler signature: its own
    /// frame is the disposable one the first musttail hop replaces, while
    /// `execImpl`'s frame — which owns the `ExecState` — sits safely beneath,
    /// reached only by the chain's single final `ret`.
    fn chainEntry(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            // Plain fn, NOT `noinline`: in this toolchain `noinline` is part
            // of the function TYPE, and a musttail caller's type must match
            // its callee's exactly — a noinline entry cannot tail-call the
            // plain handlers. The no-inline property lives at `execImpl`'s
            // call site (`@call(.never_inline, …)`) instead.
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                _ = instr; // uniform signature; nothing has executed yet
                _ = tags; // general dispatch re-derives lanes from st.regs
                _ = payloads;
                return dispatchTail(mode, st, pc, vm);
            }
        }.h;
    }

    /// `chainEntry` for a resume at `Vm.resume_at` (doc 86 §6.1): the
    /// instruction at `pc` already ran prologue steps (1)–(4), so dispatch
    /// enters at step (5).
    fn resumeEntry(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                _ = instr;
                _ = tags;
                _ = payloads;
                return dispatchObserve(mode, st, pc, &st.code[pc], vm, st.regs.tags, st.regs.payloads);
            }
        }.h;
    }

    /// What the extracted back-edge epilogue tells its trampoline to do.
    /// `dispatch_at` = the old `continue :outer` (pc possibly advanced by a
    /// chain resume): tail-dispatch at that pc with a full prologue,
    /// re-resolving NOTHING. `switch_mode_at` = park pc and flip the dispatch
    /// mode (the old `frame.pc = npc; return .switch_mode`).
    /// Doc 45 D5: the raise payload both directive unions share — a precise
    /// trace's effect error and the bytecode pc to park it at.
    const RaiseAt = struct { pc: usize, err: Error };

    // ---- doc 87 Phase 0: the glue census's events ----
    // Compiled into every build behind `self.trace.glue != null` (Bart's §8
    // follow-up decision, 2026-12-08): each tier-0 site tests the pointer
    // inline and calls out of line only when `--glue-census` is on.

    /// The frame at `depth` as the census names it.
    fn glueFrame(self: *const Vm, depth: usize) trace.glue_census.Frame {
        return .{
            .depth = depth,
            .call_seq = self.frames[depth - 1].call_seq,
            .ctx = if (self.current) |co| @intFromPtr(co) else 0,
        };
    }

    /// Trace `ct` is entered from the top frame.
    noinline fn glueArrive(self: *Vm, g: *trace.glue_census.GlueCensus, ct: *const trace.Trace) void {
        const a = ct.code.anchor;
        const f = self.glueFrame(self.depth);
        switch (trace.anchorKind(a.pc)) {
            .loop => g.arriveLoop(f, a.proto, a.pc),
            .head, .cont => g.arriveOneShot(f, trace.entryPc(a.pc)),
            .framed => unreachable, // entered from its exit, not at a dispatch
        }
    }

    /// Tier 0 is at the loop header `header` of the top frame, entering the
    /// loop or repeating it, and has not entered a trace there.
    noinline fn gluePassHeader(self: *Vm, g: *trace.glue_census.GlueCensus, proto: *const Proto, header: usize) void {
        g.passHeader(self.glueFrame(self.depth), proto, @intCast(header));
    }

    /// The top frame, at the call instruction `pc`, is about to push a
    /// frame for `callee`.
    noinline fn glueCall(self: *Vm, g: *trace.glue_census.GlueCensus, pc: usize, callee: *const Proto, protected: bool, native: bool) void {
        g.call(self.glueFrame(self.depth), @intCast(pc), .{
            .vararg = callee.is_vararg,
            .protected = protected,
            .native = native,
        });
    }

    /// The frame under the top one just pushed a metamethod's frame for
    /// `callee`, for the instruction it is in.
    noinline fn glueMetaCall(self: *Vm, g: *trace.glue_census.GlueCensus, callee: *const Proto) void {
        g.call(self.glueFrame(self.depth - 1), trace.glue_census.unknown_pc, .{
            .vararg = callee.is_vararg,
            .meta = true,
        });
    }

    /// The top frame is about to return through `instr` at `pc`; nothing
    /// of the return has run yet (its upvalues are still open).
    noinline fn glueRet(self: *Vm, g: *trace.glue_census.GlueCensus, st: *const ExecState, pc: usize, instr: *const Instr) void {
        const depth = self.depth;
        const ctl = st.frame.ctl;
        var r: trace.glue_census.RetFacts = .{
            .vararg = st.proto.is_vararg,
            .protected = ctl.protect != .none,
            .dynamic = instr.op != .halt and instr.b == bytecode.all_results,
            .upvalues = self.open_upvalue_ceiling > st.base,
            .meta = ctl.cont != .none,
            .host = depth == st.stop_depth,
        };
        if (!r.host and depth >= 2) {
            const parent = &self.frames[depth - 2];
            r.land_vararg = parent.closure.proto.is_vararg;
            r.land_protected = parent.ctl.protect != .none;
            if (!r.meta) {
                r.all = st.frame.ret_count == bytecode.all_results;
                r.land_proto = parent.closure.proto;
                r.land_pc = @intCast(parent.pc);
            }
        }
        g.ret(self.glueFrame(depth), @intCast(pc), r);
    }

    const BackEdgeDirective = union(enum) {
        dispatch_at: usize,
        switch_mode_at: usize,
        /// Doc 45 D5: relay of `EntryDirective.raise_at` — a precise
        /// trace's effect error to park at its bytecode (see that variant).
        raise_at: RaiseAt,
        /// Doc 89 §6.15 item 4: relay of `EntryDirective.enter_loop_at`,
        /// its frame motion (if any) already applied, so it carries none:
        /// the back-edge handler then needs no frame reload on its path.
        enter_loop_at: LoopEntry,
    };

    /// Doc 42 §4.4: the back-edge trampoline. Jump handlers musttail here on a
    /// real loop back-edge (target `pc <= cur_pc` while tracing is enabled),
    /// presenting the CANONICAL instruction (`patch.orig` from the patched
    /// arms); it runs the `noinline` epilogue and acts on the directive. The
    /// `frame.pc` write for a mode switch lives HERE, not in the epilogue —
    /// the epilogue must never write the jump target into `frame.pc` (§4.4
    /// invariant: `frame.pc` stays at the executed back-edge until the next
    /// prologue, except an explicit mode-switch park).
    /// The loop handlers' back-edge entry while tracing is enabled, in front of
    /// `backEdgeHandler`. A loop the JIT has given up on is gated, and its
    /// hot-count slot skips its next back-edges (`afterBackEdge`). Reaching
    /// that test through the out-of-line epilogue cost ~95 instructions per
    /// iteration, on every iteration of every untraceable loop; this handler
    /// makes the test call-free and continues at the anchor exactly as the
    /// epilogue's `.dispatch_at` would. Its own handler rather than inlined
    /// into the loop handlers, so their tracing-off paths keep their code.
    /// `.fast` only: in `.full` the epilogue also decides the switch back to
    /// `.fast`. Coverage runs need the epilogue's per-iteration attribution.
    fn gatedBackEdgeHandler(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                if (mode == .fast and !vm.trace.config.coverage and
                    vm.trace.skipGatedBackEdge(st.proto, @intCast(pc)))
                {
                    if (vm.trace.glue) |g| vm.gluePassHeader(g, st.proto, pc);
                    return dispatchTail(mode, st, pc, vm);
                }
                return @call(.always_tail, backEdgeHandler(mode), .{ st, pc, instr, vm, tags, payloads });
            }
        }.h;
    }

    fn backEdgeHandler(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                // The epilogue may run traces/drains that move the lanes;
                // dispatchTail re-derives them from `st.regs`.
                _ = tags;
                _ = payloads;
                // Doc 87 Phase 0: `pc` is the loop's header on every path
                // here. An entry the epilogue makes takes the pass back.
                if (vm.trace.glue) |g| vm.gluePassHeader(g, st.proto, pc);
                const directive = backEdgeEpilogue(mode, st, pc, instr);
                if (std.debug.runtime_safety) vm.trace.witness.root_entry.close();
                switch (directive) {
                    .dispatch_at => |npc| return dispatchTail(mode, st, npc, vm),
                    .switch_mode_at => |npc| {
                        st.frame.pc = npc;
                        return .switch_mode;
                    },
                    // Doc 45 D5: park the precise effect error at its
                    // bytecode — registers already snapshot-restored.
                    .raise_at => |r| {
                        st.frame.pc = r.pc;
                        return parkErr(st, r.err);
                    },
                    .enter_loop_at => |e| return tailEnterLoop(mode, st, e, vm),
                }
            }
        }.h;
    }

    /// Phase 0a (doc 20): what the factored entry routine tells its caller's
    /// epilogue to do. `resume_tier0` = the old `continue :outer` (pc possibly
    /// advanced by a chain resume); `switch_mode_at` = park pc and flip the
    /// dispatch mode (the old `frame.pc = pc; return .switch_mode`).
    const DeclineReason = enum {
        capacity,
        mismatch,
        unusable,
    };

    const EntryDirective = union(enum) {
        next_candidate: DeclineReason,
        resume_tier0: usize,
        switch_mode_at: usize,
        /// Doc 44 D11/D12c: the native run moved real VM frames (self-call
        /// pushes, and now return-side pops). The dispatch site must
        /// `reloadTopFrame` and dispatch the NEW top frame at this pc —
        /// `head_terminal` completions resume at the leaf's `term.aux`;
        /// `.ret_pop` completions resume the popped-into CALLER at its frozen
        /// one-past-call cursor; every other disposition (deopt, yielded cut,
        /// prologue-fail, either seed decline) resumes the leaf at pc 0,
        /// where the jfunc_head arm runs the LEAF's own walk. Only the head
        /// patch site can receive it (loop pages never emit either epilogue;
        /// cont pages enter with net 0, so their pops decline in v1).
        resume_frame_motion: usize,
        /// Doc 77 §8: a `return_closed_interp` completion: tier 0 performs
        /// only the return of the `ret_close` at this pc (`resumeClosedRet`).
        resume_closed_ret: usize,
        /// `resume_closed_ret` after native frame motion: reload the top
        /// frame first, as `resume_frame_motion` does.
        resume_frame_motion_closed_ret: usize,
        /// Doc 45 D5: a PRECISE trace's effect shim raised a runtime error
        /// (`.raise`). The executor already restored the failing
        /// op's snapshot (pre-instruction registers; the iteration's earlier
        /// heap effects stand). The consumer parks `err` with `frame.pc =
        /// pc` — the bytecode the error belongs to — WITHOUT re-executing
        /// anything (execute-once: for OOM there is no effect to redo and a
        /// tier-0 re-run would be a forbidden retry). Never `pending_error`,
        /// never a mode switch, never a sibling/chain continuation.
        raise_at: RaiseAt,
        /// `raise_at` after native frame motion: reload the top frame first.
        raise_frame_motion_at: RaiseAt,
        /// Doc 89 §6.15 item 4: a committed exit's resume action selected a
        /// loop root anchored at a raw loop header (a numeric `for` body,
        /// no `.loop` marker in front of it). The slab is coherent at the
        /// header; tier 0 enters the loop there through the dispatcher's
        /// back-edge entry (`enterLoopAt`), as the loop's own back-edge
        /// would, instead of running a body first.
        enter_loop_at: EnterLoopAt,

        /// The native run moved frames: the handler reloads the top frame
        /// before it uses `st`.
        fn movedFrames(self: *const EntryDirective) bool {
            return switch (self.*) {
                .resume_frame_motion, .resume_frame_motion_closed_ret, .raise_frame_motion_at => true,
                .enter_loop_at => |e| e.motion,
                .next_candidate, .resume_tier0, .switch_mode_at, .resume_closed_ret, .raise_at => false,
            };
        }
    };

    /// `EntryDirective.enter_loop_at`: the loop's `header` and its back-edge
    /// instruction (`back_edge`, a `for_loop`/`tfor_loop`), which the entry's
    /// trip gating reads; `motion`: the native run moved frames, so reload
    /// the top frame first. Pcs as `u32` (bytecode pcs are, `LoopExtent`):
    /// the payload must not widen `EntryDirective`, which every native
    /// entry returns by value.
    const EnterLoopAt = struct { header: u32, back_edge: u32, motion: bool = false };

    /// A loop to enter at its `header` through `backEdgeHandler`, with its
    /// canonical back-edge instruction at `back_edge`.
    const LoopEntry = struct { header: u32, back_edge: u32 };

    /// Act on `EntryDirective.enter_loop_at` from a handler: reload the top
    /// frame after frame motion, then enter the loop (`tailEnterLoop`).
    inline fn enterLoopAt(comptime mode: ExecMode, st: *ExecState, e: EnterLoopAt, vm: *Vm) HandlerResult {
        if (e.motion) reloadTopFrame(st);
        return tailEnterLoop(mode, st, .{ .header = e.header, .back_edge = e.back_edge }, vm);
    }

    /// Enter loop `e` at its header through `backEdgeHandler`, presenting
    /// the canonical back-edge instruction, as the loop's own back-edge does.
    inline fn tailEnterLoop(comptime mode: ExecMode, st: *ExecState, e: LoopEntry, vm: *Vm) HandlerResult {
        if (std.debug.runtime_safety) vm.trace.witness.root_entry.open(st.proto, e.header);
        vm.trace.coverage_no_lap = vm.trace.config.coverage;
        return @call(.always_tail, backEdgeHandler(mode), .{ st, e.header, &st.proto.code[e.back_edge], vm, st.regs.tags, st.regs.payloads });
    }

    /// Doc 89 §6.19: the loop to enter when a run the ledger cap cut short
    /// stopped at raw loop header `pc`, which has a trace. Only called after
    /// the capped burst made forward progress (`result.completed > 0 or
    /// chain.completed > 0`): no path may re-enter native code on the same
    /// iteration without progress. Resuming tier 0 on a productive cap-yield
    /// would interpret one lap per full ledger, and a call in that lap runs
    /// traces under its own activation, which demotes the silent set the
    /// ledger has just promoted: the cycle then never runs silently. Null
    /// when a collection or an interrupt is due, which tier 0's next dispatch
    /// serves. A marker loop needs none of this: its patched entry takes the
    /// resume.
    fn loopToReenter(self: *Vm, proto: *const Proto, pc: u32) ?EnterLoopAt {
        if (self.heap.shouldCollect()) return null;
        const ext = bytecode.loopExtentFor(proto, pc) orelse return null;
        if (ext.back_edge_op != .for_loop and ext.back_edge_op != .tfor_loop) return null;
        if (!self.trace.hasTrace(.{ .proto = proto, .pc = pc, .proto_id = proto.id })) return null;
        self.trace.ledger_cap_reentries +|= 1;
        return .{ .header = pc, .back_edge = ext.back_edge_pc };
    }

    /// The resume a `.terminal` completion hands tier 0: at `term.aux`, with
    /// a `ret_close`'s closes done for `return_closed_interp` (doc 77 §8).
    /// `motion`: the native run moved frames (a pushed descent).
    fn terminalDirective(term: trace.trace_ir.IrInstr, comptime motion: bool) EntryDirective {
        const rpc: usize = @intCast(term.aux);
        const closed = term.a == @backingInt(trace.trace_ir.TerminalKind.return_closed_interp);
        if (motion) return if (closed) .{ .resume_frame_motion_closed_ret = rpc } else .{ .resume_frame_motion = rpc };
        return if (closed) .{ .resume_closed_ret = rpc } else .{ .resume_tier0 = rpc };
    }

    /// Same-anchor trial-walk cap (visited/dead arrays; `dead ⊆ visited`).
    const trial_visited_cap = 8;

    /// Walk-owned state the entry routine reads/appends: the visited prefix
    /// (chain exclusion sets) and the widen-eviction dead list. The
    /// `.jfor_loop` arm (doc 20 Phase 1) passes `{ct}` — the chain-exclusion
    /// invariant is `ct ∈ visited` — and an empty dead list.
    const TrialWalkCtx = struct {
        visited: []const *trace.Trace,
        dead: *WalkDead,
    };

    /// The trial walk's widen-eviction dead list (`dead ⊆ visited`, capped
    /// alike). `retire` submits the batch and EMPTIES the list, so the entry
    /// routine's early-return retire and the walk owner's post-walk retire
    /// can never both submit it: `removeTraces` destroys the records, and a
    /// second submission would dereference freed traces (doc 61 Phase Q
    /// review — the old per-trace `removeTrace` searched the cache first, so
    /// a repeat was a silent no-op).
    pub const WalkDead = struct {
        items: [trial_visited_cap]*trace.Trace = undefined,
        len: usize = 0,

        pub fn full(self: *const WalkDead) bool {
            return self.len == self.items.len;
        }

        pub fn add(self: *WalkDead, t: *trace.Trace) void {
            std.debug.assert(!self.full());
            self.items[self.len] = t;
            self.len += 1;
        }

        pub fn has(self: *const WalkDead, t: *const trace.Trace) bool {
            for (self.items[0..self.len]) |d| if (d == t) return true;
            return false;
        }

        pub fn retire(self: *WalkDead, ts: *trace.TraceState) void {
            if (self.len == 0) return;
            const batch = self.items[0..self.len];
            self.len = 0;
            ts.removeTraces(batch);
        }
    };

    /// The exclusion set a same-anchor sibling chain starts from
    /// (`driveChain`'s `initially_excluded`): the walk's `visited` set, so
    /// the chain neither re-runs the trace just entered nor a sibling
    /// already tried on this back-edge, plus `final` when the native run
    /// fused into a child (`final != ct`). A fused child lives at its own
    /// anchor and is not in `visited` (which holds only the traces
    /// trial-entered at THIS anchor); without it a retry could re-pick the
    /// child that just failed its prologue (doc 17 2.3c-0d).
    ///
    /// `final` goes FIRST (blocker-3 fix): `driveChain` copies the set into
    /// its own `[8]` visited and stops at 8, so a trailing `final` would be
    /// truncated away when the walk already visited 8 traces. An
    /// already-visited sibling is dropped instead, which is harmless:
    /// `driveChain` bounds its own hops regardless.
    ///
    /// Built at the two sibling-chain sites, not on every entry: a run that
    /// leaves through its loop-done exit reaches neither.
    const ChainExclusion = struct {
        items: [trial_visited_cap + 1]*trace.Trace = undefined,
        len: usize = 0,

        fn of(final: *trace.Trace, ct: *trace.Trace, visited: []const *trace.Trace) ChainExclusion {
            var x: ChainExclusion = .{};
            if (final != ct) {
                x.items[0] = final;
                x.len = 1;
            }
            for (visited) |v| {
                if (x.len >= x.items.len) break;
                x.items[x.len] = v;
                x.len += 1;
            }
            return x;
        }

        fn slice(self: *const ChainExclusion) []const *trace.Trace {
            return self.items[0..self.len];
        }
    };

    /// Phase 0a (doc 20 §R1-4/§R3-3): the single factored per-candidate entry +
    /// receipt routine — seed resolution, scratch borrow, coverage brackets,
    /// `safe_to_arm`, `disarmAllLinks`, `tryArmSiblingHandoff`,
    /// `prepareNativeEntry`, native/tier-1a execution, and the FULL result
    /// grammar (silent + multi-row ledger drains, hotexit counting, receipts,
    /// continuation/prime arming, chain driving, the T3 handoff). Moved verbatim
    /// from the same-anchor trial walk; both the walk and (Phase 1) the
    /// `.jfor_loop` arm call it and act on the returned directive in their own
    /// caller-owned epilogue — the future safe-point drain site (doc 20).
    /// Doc 44 D9: the quiet predicate. Returns the compiled page iff NOTHING
    /// that could observe, steer, or account this head episode beyond the
    /// minimal receipt is live — every check is an O(1) load, computed fresh
    /// per entry (no cached flag to drift; the `captureProvenanceVerdicts`
    /// emptiness-over-counter rule). Each line names the machinery it proves
    /// inert; a false anywhere routes to the full `enterSelectedTrace`, so
    /// non-quiet states are byte-identical to before by construction.
    fn headEpisodeQuiet(self: *Vm, ct: *trace.Trace) ?*const nativegen.CompiledTrace {
        const ts = &self.trace;
        // `.compiled` alone ≠ "the config would run it native" (round 3).
        if (!ts.config.native_codegen) return null;
        if (ct.native != .compiled) return null;
        const nt = &ct.native.compiled;
        // The one decline needing the tier-1a rerun machinery.
        if (nt.has_hash_seed) return null;
        const phys = &ts.registry.native_physical;
        // Doc 44 D10 (quiet v2): armed links no longer force the full path —
        // a fused multi-row result routes through `consumeHeadBurst`, which
        // validates every transition against the live registry. This also
        // closes a Z-6 generality gap: v1's global `armedLinks` check made
        // the quiet path dead in any program with armed LOOP links.
        // `applyPendingDisarms`/`drainBarrier`/`syncNativeInvalidation` no-op.
        if (phys.pending_demote.items.len != 0 or phys.pending_teardown != .none) return null;
        if (phys.provenance_invalidated) return null;
        // `applyPendingDisarms` also syncs this field unconditionally; a
        // mismatch takes one full entry to synchronize (round 3).
        if (phys.debug_log != ts.config.debug_log) return null;
        // `prepareNativeEntry` sweeps only activation sets (residents are exempt);
        // one-shot traces never join a promoted set, so `silentStaging()` stays idle.
        if (phys.activation_set_count != 0) return null;
        // One-shot entries only touch provenance via `drainProvenanceArms`, which
        // is an O(1) no-op unless a drain is pending.
        if (ts.provenance_edges.items.len != 0 and
            (ts.provenance_arms_pending or
                (ts.provenance_arms_episode_pending and ts.liveEpisodeProto() != ts.provenance_drain_episode)))
            return null;
        if (ts.pending_sibling_arm != null or ts.pending_bridge_arm != null) return null;
        // Frame-link requests are consumed only by the full entry path.
        if (ts.pending_ret_cont_arm != null or ts.pending_call_head_arm != null) return null;
        // `accountRegionProfit` returns false with nothing mutated ⇒ legacy
        // receipt. Asked of this trace, not of the program: an admitted
        // region elsewhere does not touch a receipt of a trace outside it
        // (`RegionPolicy.receiptInertFor`). A one-shot trace is outside
        // every region, so only the stitched loop root pays the lookup.
        if (!ts.region_policy.noOpenActivation()) return null;
        if (!trace.isOneShotAnchor(ct.code.anchor.pc)) {
            if (!ts.region_policy.receiptInertFor(ct.id)) return null;
        } else if (std.debug.runtime_safety) {
            std.debug.assert(ts.region_policy.receiptInertFor(ct.id));
        }
        // The legacy productive receipt's two removals are keyed on THIS
        // anchor, so they no-op exactly when the anchor is in neither map
        // (doc 84 §4.1: per anchor, not "both maps empty" program-wide).
        // A dispatch-gated anchor takes the full path, which owns its gate.
        ts.assertAnchorMarks(ct);
        if (ct.anchor_penalty or ct.anchor_gate) return null;
        // Coverage runs want the tsc stamps (`--jit-stats` attribution).
        if (ts.config.coverage) return null;
        return nt;
    }

    /// Doc 44 D10: consume the walk-local head-handoff evidence at a terminal
    /// completion. If an EARLIER trace in this same `enterPatchedTrace` walk
    /// zero-exited on a real guard deopt and a DIFFERENT trace has now
    /// completed the call, that is one observation of the handoff-profitable
    /// pattern — charge the existing Part-S watch on the failer's exit
    /// (`noteSiblingTerminal`), which arms `.sibling_handoff` at `hotguard`.
    /// Shared by the quiet and full terminal consumers; clears the channel
    /// unconditionally (one observation per walk, by design).
    ///
    /// Doc 84 §4.3: the test for standing evidence is inline; a completion
    /// with none (the usual one) makes no call.
    inline fn consumeHeadWalkFail(self: *Vm, completed_id: u32) void {
        if (self.trace.head_walk_fail == null) return;
        self.chargeHeadWalkFail(completed_id);
    }

    noinline fn chargeHeadWalkFail(self: *Vm, completed_id: u32) void {
        const ts = &self.trace;
        const fk = ts.head_walk_fail orelse return;
        ts.head_walk_fail = null;
        if (fk.trace_id == completed_id) return;
        const failer = ts.traceById(fk.trace_id) orelse return;
        ts.noteSiblingTerminal(failer, fk.exit_instr);
    }

    /// Doc 44 D10: merge the last burst's entered-owner ids into the head
    /// walk's visited set — a burst owner already ran this activation and must
    /// not be re-selected by `nextTraceExcluding`. Deduped against the ids
    /// already visited; when the buffer fills, remaining ids are dropped and
    /// the walk's own cap branch reports truncation. Clears the scratch so a
    /// non-burst entry later in the walk merges nothing.
    fn mergeHeadBurstVisited(self: *Vm, visited: []*trace.Trace, nvisited: *usize) void {
        const ts = &self.trace;
        outer: for (ts.head_burst_visited[0..ts.head_burst_visited_len]) |vid| {
            if (nvisited.* >= visited.len) break;
            const t = ts.traceById(vid) orelse continue;
            for (visited[0..nvisited.*]) |v| {
                if (v == t) continue :outer;
            }
            visited[nvisited.*] = t;
            nvisited.* += 1;
        }
        ts.head_burst_visited_len = 0;
    }

    /// Doc 44 D10: the fused head-burst consumer. A head entry whose armed
    /// `.sibling_handoff` slot fired returns a multi-row ledger describing the
    /// whole native chain: `[A.deopt…, terminal]` where every intermediate row
    /// is an armed pre-effect branch-guard deopt that dispatched into the next
    /// row's owner, and the terminal row is one of the closed head grammar's
    /// five shapes (`head_terminal` completion, final `.deopt` zero exit,
    /// full-cap `.yielded` cut, `prologue_fail`, `seed_capacity_decline` —
    /// `seed_hash_decline` is excluded at ARM time). MUST run BEFORE the
    /// scalar terminal / head-zero consumers: those read only the terminal
    /// body's scalars and would silently drop the intermediate rows'
    /// accounting (round 4's factual correction — no panic saves us here; the
    /// `replayLedger` `head_terminal` panics are a backstop for ledgers that
    /// leak PAST this consumer, not a substitute for it).
    ///
    /// Ledger-shape violations panic in release too: a malformed burst means
    /// native code jumped somewhere the registry never armed — continuing
    /// would account (and resume) against fiction.
    /// Doc 44 D10/D11: resolve a fused-head-ledger row's owner and validate
    /// that it is a head trace of this anchor. Shared by `consumeHeadBurst`
    /// and the D11 pushed-descent consumer; violations panic in release too —
    /// a malformed ledger means native code jumped somewhere the registry
    /// never armed, and continuing would account (and resume) against fiction.
    /// (D12b round 6 change 4: validation is EXACT-anchor — a proto can now
    /// carry several one-shot anchors, and a row fused under anchor A must
    /// never validate against an entry at anchor B.)
    fn resolveHeadRowOwner(self: *Vm, row_id: u32, proto: *const Proto, anchor_pc: u32) *trace.Trace {
        const ts = &self.trace;
        const owner = ts.traceById(row_id) orelse @panic("head burst: row owner did not resolve");
        if (owner.code.anchor.proto != proto or owner.code.anchor.pc != anchor_pc)
            @panic("head burst: row owner is not a one-shot trace of this exact anchor");
        return owner;
    }

    /// Doc 44 D10/D11: validate + account one INTERMEDIATE fused-head row —
    /// an armed pre-effect branch-guard deopt that dispatched into
    /// `next_owner`, checked against the LIVE registry (adjacency per row).
    /// Entered-and-handed-off accounting: NO zero receipt (a sibling went on
    /// to finish the call) and NO hot-exit charge (the exit is already
    /// armed); the candidate charge resets the refusal streak, which
    /// `accountTraceRun` alone does not (round 4). Shared by
    /// `consumeHeadBurst` and the D11 pushed-descent consumer.
    /// Doc 89 §6.16 R4: a one-shot trace's guard exit leaves the entry state
    /// and replays from the entry pc. Every one-shot consumer relies on it
    /// (`.next_candidate`, the walk-fail evidence, the leaf resume at the
    /// entry), and a committed one-shot trace keeps it by merging every exit
    /// (`mergeEntryExits`). An `inline_effects` trace's exits that restore a
    /// record have their own arms.
    /// Safe builds only.
    inline fn assertOneShotReplays(owner: *const trace.Trace, exit: u32) void {
        if (!std.debug.runtime_safety) return;
        if (owner.code.inline_effects or exit >= owner.code.instrs.len) return;
        std.debug.assert(owner.code.exitReplaysEntry(exit));
    }

    fn accountHeadIntermediateRow(
        self: *Vm,
        owner: *trace.Trace,
        row: trace_exec.LedgerEntry,
        next_id: u32,
        seg_local: usize,
    ) void {
        const ts = &self.trace;
        if (row.kind != .deopt or row.outcome != .normal)
            @panic("head burst: intermediate row is not a dispatched deopt");
        const next_owner = ts.traceById(next_id) orelse
            @panic("head burst: successor owner did not resolve");
        if (!ts.hasArmedSiblingHandoff(owner, row.exit, next_owner))
            @panic("head burst: transition has no armed sibling handoff");
        assertOneShotReplays(owner, row.exit);
        ts.accountTraceRun(owner, seg_local);
        trace.TraceState.accountCandidateCharge(owner, .entered);
    }

    fn consumeHeadBurst(
        self: *Vm,
        ct: *trace.Trace,
        result: trace_exec.ExecResult,
        ledger: []const trace_exec.LedgerEntry,
        proto: *const Proto,
    ) EntryDirective {
        const ts = &self.trace;
        std.debug.assert(ledger.len > 1);
        if (ledger[0].id != ct.id) @panic("head burst: row 0 owner is not the entered trace");
        // Publish every entered owner for the walk's visited merge (deduped;
        // overflow stops recording — the walk's cap branch owns truncation).
        ts.head_burst_visited_len = 0;
        var i: usize = 0;
        while (i < ledger.len) : (i += 1) {
            const row = ledger[i];
            const owner = self.resolveHeadRowOwner(row.id, proto, ct.code.anchor.pc);
            if (dedup: {
                for (ts.head_burst_visited[0..ts.head_burst_visited_len]) |vid| {
                    if (vid == owner.id) break :dedup false;
                }
                break :dedup ts.head_burst_visited_len < ts.head_burst_visited.len;
            }) {
                ts.head_burst_visited[ts.head_burst_visited_len] = owner.id;
                ts.head_burst_visited_len += 1;
            }
            // Heads never increment `rbx` (no `.loop` terminal), but read the
            // segment local off the cumulative column anyway — the accounting
            // stays correct if a future head shape ever commits iterations.
            const seg_local: usize = row.cum - (if (i == 0) 0 else ledger[i - 1].cum);
            if (i != ledger.len - 1) {
                // INTERMEDIATE row: an armed dispatch, validated against the
                // live registry (adjacency per row — round 4; shared core).
                self.accountHeadIntermediateRow(owner, row, ledger[i + 1].id, seg_local);
                continue;
            }
            // TERMINAL row.
            switch (row.kind) {
                .head_terminal => {
                    if (row.outcome != .normal) @panic("head burst: yielded head_terminal");
                    if (row.exit >= owner.code.instrs.len or owner.code.instrs[row.exit].op != .terminal)
                        @panic("head burst: head_terminal row does not name a terminal instr");
                    const term = owner.code.instrs[row.exit];
                    ts.dbg("head-burst terminal: rows={d} final t={d} resume={d}", .{ ledger.len, owner.id, term.aux });
                    // Verbatim the scalar terminal consumer's receipt: one
                    // completed head run, productive (clears penalty/gate).
                    ts.onSideExitReceipt(owner, 1, row.exit, 1, .deferred, .entered);
                    self.noteHostCallTerminal(term);
                    ts.noteHeadSiblingCompletion(.{ .proto = owner.code.anchor.proto, .pc = owner.code.anchor.pc, .proto_id = owner.code.anchor.proto_id }, owner.id);
                    self.consumeHeadWalkFail(owner.id);
                    return terminalDirective(term, false);
                },
                .deopt => {
                    assertOneShotReplays(owner, row.exit);
                    if (row.outcome == .yielded) {
                        // Full-cap forced yield: the chain was CUT, not
                        // failed — regs are entry-coherent (pre-effect
                        // guards only), so fall back to the walk. No
                        // hot-exit charge and no handoff evidence (the
                        // last exit is armed and live); the zero receipt
                        // keeps the thrash gate able to retire a
                        // pathological ping-pong pair.
                        if (ledger.len != trace_exec.LEDGER_CAP)
                            @panic("head burst: yielded row below full cap");
                        ts.dbg("head-burst yield: rows={d} last t={d} exit={d}", .{ ledger.len, owner.id, row.exit });
                        // Non-branch specialization handoffs (`guard_lane` / `guard_absent`)
                        // can form a 2-cycle if a 3rd runtime shape fails both siblings.
                        // Break any cycle on the very first full-cap yield and pin the
                        // exit ineligible so it cannot re-arm into a ping-pong loop.
                        if (row.exit < owner.code.instrs.len) {
                            const yop = owner.code.instrs[row.exit].op;
                            if (yop == .guard_lane or yop == .guard_absent) {
                                var li = ts.registry.native_physical.armedLinks().len;
                                while (li > 0) {
                                    li -= 1;
                                    const al = ts.registry.native_physical.armedLinks()[li];
                                    if (al.kind == .sibling_handoff and al.parent == owner and al.slot_index == row.exit) {
                                        ts.disarmLinkAt(li);
                                        break;
                                    }
                                }
                                if (row.exit < 64)
                                    owner.sibling_banned_exits |= @as(u64, 1) << @intCast(row.exit);
                                owner.sibling_reject_exit = row.exit;
                            }
                        }
                        ts.onSideExitReceipt(owner, seg_local, row.exit, seg_local, .deferred, .entered);
                        return .{ .next_candidate = .unusable };
                    }
                    // Real zero exit of the LAST owner — verbatim the scalar
                    // head zero-exit consumer, including the walk-local
                    // handoff evidence (a later completer may extend the
                    // chain by arming THIS exit).
                    ts.dbg("head zero-exit: trace={d} native={} reason={s} exit={d} completed={d}", .{ owner.id, true, @tagName(row.reason), row.exit, row.cum });
                    if (ts.head_walk_fail == null and row.exit != std.math.maxInt(u32))
                        ts.head_walk_fail = .{ .trace_id = owner.id, .exit_instr = row.exit };
                    ts.noteTakenExit(owner, row.exit, seg_local, .legacy);
                    ts.onSideExitReceipt(owner, seg_local, row.exit, seg_local, .deferred, .entered);
                    return .{ .next_candidate = .unusable };
                },
                .prologue_fail => {
                    // A fused successor's hoisted entry-type guard failed:
                    // scalar semantics (`exit == maxInt` bounds-refuses the
                    // hot-exit charge inside), `.entry_refusal` charge kind.
                    ts.dbg("head zero-exit: trace={d} native={} reason={s} exit={d} completed={d}", .{ owner.id, true, @tagName(row.reason), row.exit, row.cum });
                    ts.noteOneShotPrologueFail(owner);
                    ts.onSideExitReceipt(owner, seg_local, row.exit, seg_local, .deferred, .entry_refusal);
                    return .{ .next_candidate = .unusable };
                },
                .seed_capacity_decline => {
                    // Verbatim scalar decline semantics: no receipt, no
                    // strike — an entry-condition decline, not a failure.
                    ts.dbg("seed-capacity-decline: trace={d} anchor={d}", .{ owner.id, owner.code.anchor.pc });
                    ts.seed_capacity_declines +|= 1;
                    return .{ .next_candidate = .capacity };
                },
                .seed_mismatch_decline => {
                    ts.dbg("seed-mismatch-decline: trace={d} anchor={d}", .{ owner.id, owner.code.anchor.pc });
                    ts.seed_mismatch_declines +|= 1;
                    return .{ .next_candidate = .mismatch };
                },
                // Doc 89 §6.17 P2: only an `inline_effects` one-shot restores
                // a record (an ordinary committed one merges every exit).
                .committed => {
                    std.debug.assert(owner.code.inline_effects);
                    std.debug.assert(result.exit_reason == .committed);
                    std.debug.assert(result.snapshot_id >= 1 and result.snapshot_id <= owner.code.exit_snapshots.len);
                    const snap = owner.code.exit_snapshots[result.snapshot_id - 1];
                    std.debug.assert(snap.frames_len == 0 and snap.register_count == proto.num_registers);
                    std.debug.assert(snap.resume_pc < proto.code.len);
                    ts.dbg("head-burst precise-resume: trace={d} exit={d} snap={d} resume_pc={d} loop={} pre={}", .{ owner.id, row.exit, result.snapshot_id, snap.resume_pc, ts.dbgOn() and trace.anchorKind(owner.code.anchor.pc) == .loop, ts.dbgOn() and trace.TraceState.exitIsMergeCandidate(owner, row.exit) });
                    ts.precise_resumes +|= 1;
                    ts.onSideExitReceipt(owner, seg_local, row.exit, seg_local, .deferred, .entered);
                    if (snap.resume_pc == trace.entryPc(owner.code.anchor.pc)) return .{ .next_candidate = .unusable };
                    return .{ .resume_tier0 = @intCast(snap.resume_pc) };
                },
                .raise => {
                    std.debug.assert(owner.code.inline_effects);
                    std.debug.assert(result.exit_reason == .raise);
                    std.debug.assert(result.snapshot_id >= 1 and result.snapshot_id <= owner.code.exit_snapshots.len);
                    const snap = owner.code.exit_snapshots[result.snapshot_id - 1];
                    std.debug.assert(snap.frames_len == 0 and snap.register_count == proto.num_registers);
                    std.debug.assert(snap.resume_pc < proto.code.len);
                    const err: Error = self.raisedError(result.runtime_error);
                    ts.dbg("head-burst precise-error: trace={d} exit={d} snap={d} raise_pc={d}", .{ owner.id, row.exit, result.snapshot_id, snap.resume_pc });
                    ts.precise_errors +|= 1;
                    return .{ .raise_at = .{ .pc = @intCast(snap.resume_pc), .err = err } };
                },
                else => @panic("head burst: terminal row kind outside the head grammar"),
            }
        }
        unreachable;
    }

    /// Doc 44 D11: the pushed-descent consumer — a SIBLING of
    /// `consumeHeadBurst` sharing the factored row-validation/accounting core
    /// but NONE of the walk-local state: no `head_burst_visited` publication
    /// and no `.next_candidate` — every disposition converts directly to
    /// `.resume_frame_motion` (the top frame is now the descent's leaf; the
    /// entry activation's walk cannot continue against it). D12a amended the
    /// original "no `head_walk_fail` pairing" rule with the two ACTIVATION-
    /// CORRECT evidence flows: the A1 funnel pairs a standing walk failer
    /// with the ENTERED trace (the descent handled the entry activation's
    /// call), and the A2 carry hands the final deopt — which happened in the
    /// LEAF activation — to the leaf's own walk, `call_seq`-pinned. Rows in
    /// between still cross activations and still pair nothing. The terminal
    /// grammar is SIX-way — the post-push `ordinary_entry` re-runs both the
    /// seed and hoisted-type prologues, so both seed declines can surface
    /// mid-descent; `seed_hash_decline` must NOT take the scalar tier-1a
    /// rerun (it would execute against the ENTRY activation's base/closure) —
    /// the reloaded leaf's own jfunc_head walk makes the rerun/downgrade
    /// decision (round 5 change 3). Non-terminal leaf dispositions charge
    /// NOTHING here: the leaf resumes at pc 0 where its own walk re-runs the
    /// entry and charges penalty / D8 wants / D10 evidence per-activation
    /// exactly as scalar entries do.
    fn consumePushedDescent(
        self: *Vm,
        ct: *trace.Trace,
        result: trace_exec.ExecResult,
        proto: *const Proto,
    ) EntryDirective {
        const ts = &self.trace;
        std.debug.assert(result.pushed_frames > 0);
        // D12c: a borrowed pop (a frame the episode did not push) credits
        // `pushed_frames` as it pops, so `popped <= pushed` still holds.
        std.debug.assert(result.popped_frames <= result.pushed_frames);
        // The push sequence declines while a region activation is open (the
        // `descent_ok` gate), and heads never enter promoted silent cycles —
        // a silent descent result means native ran a shape the registry
        // never armed.
        if (result.silent_active != 0) @panic("pushed descent: silent result");
        if (result.ledger_len == 0) @panic("pushed descent: empty ledger");
        // Doc 54 P2: a row-free episode has NO positional grammar — zero
        // intermediate rows, and a final row owned by the exiting page
        // rather than the entered trace. Its accounting comes from the
        // touched-slot drain instead.
        if (result.frame_motion_taken) return self.consumeMotionTotals(ct, result, proto);
        const ledger = ts.ledger_scratch[0..result.ledger_len];
        if (ledger[0].id != ct.id) @panic("pushed descent: row 0 owner is not the entered trace");
        // Doc 44 D12a (A1): ONE evidence funnel per consumed descent, keyed on
        // the ENTERED trace — never the final row's owner (an armed handoff
        // diverges them, and `noteHeadSiblingCompletion` deliberately keeps a
        // want alive when the completer equals its source). A descent that
        // pushed real frames handled the entry activation's call productively:
        // pair a standing walk failer with it (`noteSiblingTerminal(failer)`
        // — arming failer@exit → this trace at `hotguard`), and retire a
        // standing head want exactly as a terminal completion does (without
        // this, the want lingers under descents and re-records duplicate
        // shapes to the population cap). Runs exactly once, disposition-
        // independent; the genuine `head_terminal` receipt stays separate.
        ts.noteHeadSiblingCompletion(.{ .proto = ct.code.anchor.proto, .pc = ct.code.anchor.pc, .proto_id = ct.code.anchor.proto_id }, ct.id);
        self.consumeHeadWalkFail(ct.id);
        var i: usize = 0;
        while (i < ledger.len) : (i += 1) {
            const row = ledger[i];
            const owner = ts.traceById(row.id) orelse @panic("pushed descent: row owner did not resolve");
            if (owner.code.anchor.proto != proto) @panic("pushed descent: row owner proto mismatch");
            if (!trace.isOneShotAnchor(owner.code.anchor.pc))
                @panic("pushed descent: loop owner in one-shot ledger");
            if (row.outcome == .yielded) {
                if (i != ledger.len - 1 or ledger.len != trace_exec.LEDGER_CAP)
                    @panic("pushed descent: yield must end a full ledger");
                ts.frame_link_cap_yields +|= 1;
            }
            const seg_local: usize = row.cum - (if (i == 0) 0 else ledger[i - 1].cum);
            if (i != ledger.len - 1) {
                const next_owner = ts.traceById(ledger[i + 1].id) orelse @panic("pushed descent: successor did not resolve");
                switch (row.kind) {
                    .ret_pop => {
                        if (!ts.hasArmedFrameLink(owner, trace.entryPc(next_owner.code.anchor.pc), next_owner, .ret_cont))
                            @panic("pushed descent: ret_pop without live ret_cont");
                        ts.ret_cont_link_hits +|= 1;
                        ts.accountTraceRun(owner, seg_local);
                        trace.TraceState.accountCandidateCharge(owner, .entered);
                    },
                    .call_push => {
                        if (!ts.hasArmedFrameLink(owner, row.exit, next_owner, .call_head))
                            @panic("pushed descent: call_push without live call_head");
                        ts.call_head_link_hits +|= 1;
                        ts.accountTraceRun(owner, seg_local);
                        trace.TraceState.accountCandidateCharge(owner, .entered);
                    },
                    else => self.accountHeadIntermediateRow(owner, row, ledger[i + 1].id, seg_local),
                }
                continue;
            }
            // TERMINAL row.
            return self.consumeDescentTerminalRow(owner, row, result, ledger.len);
        }
        unreachable;
    }

    /// Doc 44 D11 / doc 54 P2: the shared TERMINAL-row disposition of a
    /// pushed-descent episode — factored out of `consumePushedDescent`'s
    /// positional walk so the row-free totals path (`consumeMotionTotals`)
    /// dispatches the identical six-way grammar on its single final row.
    /// `ledger_len` is the consumed ledger's length (always 1 on the totals
    /// path, where the full-cap `.yielded` shapes are structurally
    /// impossible and the caller has already rejected them).
    fn consumeDescentTerminalRow(
        self: *Vm,
        owner: *trace.Trace,
        row: trace_exec.LedgerEntry,
        result: trace_exec.ExecResult,
        ledger_len: usize,
    ) EntryDirective {
        const ts = &self.trace;
        switch (row.kind) {
            .head_terminal => {
                // The descent's LAST activation refused a further push
                // (depth/capacity wall, rebound callee, …) and ran the
                // plain terminal: a genuine completion of that
                // activation's body. Verbatim the scalar terminal
                // receipt; the reloaded leaf resumes AT the unexecuted
                // self-call, which tier-0 re-executes generically
                // (raising any overflow error with intact frames).
                if (row.outcome != .normal) @panic("pushed descent: yielded head_terminal");
                if (row.exit >= owner.code.instrs.len or owner.code.instrs[row.exit].op != .terminal)
                    @panic("pushed descent: head_terminal row does not name a terminal instr");
                const term = owner.code.instrs[row.exit];
                ts.dbg("pushed-descent terminal: pushed={d} rows={d} final t={d} resume={d}", .{ result.pushed_frames, ledger_len, owner.id, term.aux });
                ts.onSideExitReceipt(owner, 1, row.exit, 1, .deferred, .entered);
                self.noteHostCallTerminal(term);
                // D12a: want retirement moved to the single funnel above
                // (keyed on the ENTERED trace, round-6 change 5 — a second
                // call here would double-fire with a different id).
                return terminalDirective(term, true);
            },
            .call_push => {
                // A cont page committed a real push but its call-head slot
                // missed (or the cap forced a cut before the jump). The new
                // top frame is the callee at pc 0. Record the deterministic
                // arm request only here, after observing the actual push;
                // the next selected head page supplies the child.
                if (row.outcome == .yielded and ledger_len != trace_exec.LEDGER_CAP)
                    @panic("pushed descent: yielded call_push below full cap");
                if (row.exit >= owner.code.instrs.len or owner.code.instrs[row.exit].op != .terminal)
                    @panic("pushed descent: final call_push does not name a terminal instr");
                if (trace.anchorKind(owner.code.anchor.pc) != .cont)
                    @panic("pushed descent: final call_push owner is not cont");
                ts.onSideExitReceipt(owner, 1, row.exit, 1, .deferred, .entered);
                // A cap cut followed an already armed slot, not a miss.
                if (row.outcome == .normal) {
                    owner.call_head_watch_count +|= 1;
                    if (owner.call_head_watch_count >= ts.config.hotguard) {
                        owner.call_head_watch_count = 0;
                        ts.fileCallHeadArm(owner, row.exit, self.frames[self.depth - 1].call_seq);
                    }
                }
                return .{ .resume_frame_motion = 0 };
            },
            .ret_pop => {
                // Doc 44 D12c: the final activation COMMITTED a native
                // frame pop (`return_interp` terminal, inline pop) — the top
                // frame is the popped-into CALLER and its `pc` is the
                // frozen one-past-call cursor the push wrote. Resume
                // there: that pc may hold a `jcont` patch, making the
                // continuation the very next episode (`.ret_cont` links
                // will later take this hop without leaving native). A
                // DECLINED final pop appends `head_terminal` instead and
                // takes the arm above (leaf re-executes its `ret`).
                if (row.outcome == .yielded and ledger_len != trace_exec.LEDGER_CAP)
                    @panic("pushed descent: yielded ret_pop below full cap");
                if (result.popped_frames == 0) @panic("pushed descent: ret_pop row without pops");
                if (row.exit >= owner.code.instrs.len or owner.code.instrs[row.exit].op != .terminal)
                    @panic("pushed descent: ret_pop row does not name a terminal instr");
                ts.dbg("pushed-descent ret-pop: pushed={d} popped={d} rows={d} final t={d} resume={d}", .{ result.pushed_frames, result.popped_frames, ledger_len, owner.id, self.frames[self.depth - 1].pc });
                ts.onSideExitReceipt(owner, 1, row.exit, 1, .deferred, .entered);
                const resume_pc: u32 = @intCast(self.frames[self.depth - 1].pc);
                ts.noteRetContTransition(owner, resume_pc, self.frames[self.depth - 1].call_seq);
                // Tier-0's `opRet` counts each return toward the CALLER's
                // continuation anchor; a native pop that ends the episode
                // at a resume pc is that same return. Without the count a
                // continuation whose returns are all popped natively (a
                // borrowed pop — the frame's tier-0 push predates the
                // episode) never gets hot, and `noteRetContTransition`'s
                // arm request has no child to link.
                const top = &self.frames[self.depth - 1];
                if (top.ctl.protect == .none)
                    ts.onRetResume(top.closure.proto, resume_pc, top.base, top.call_seq, self.cachedCodeFor(top, top.closure.proto));
                return .{ .resume_frame_motion = resume_pc };
            },
            .deopt => {
                // Guard deopt at some depth (normal), or a full-cap
                // `.yielded` cut: either way the deopt flush left the
                // LEAF window coherent at pc 0 and the leaf's own walk
                // owns the event's accounting on re-entry — charging it
                // here too would double-count one semantic failure.
                if (row.outcome == .yielded and ledger_len != trace_exec.LEDGER_CAP)
                    @panic("pushed descent: yielded row below full cap");
                assertOneShotReplays(owner, row.exit);
                // Doc 44 D12a (A2): the final real-guard deopt happened IN
                // the leaf activation — carry it as walk-local failer
                // evidence for the leaf's own upcoming walk, pinned to the
                // leaf frame's `call_seq` (consume-or-discard at the walk
                // start). Never for `.yielded` (a CUT, not a failure —
                // the last exit is armed and live, the D10 rationale) and
                // only for a real guard exit (the scalar provenance bar).
                if (row.outcome == .normal and row.exit != std.math.maxInt(u32)) {
                    ts.pending_descent_fail = .{
                        .exit = .{ .trace_id = owner.id, .exit_instr = row.exit },
                        .call_seq = self.frames[self.depth - 1].call_seq,
                    };
                }
                ts.dbg("pushed-descent deopt: pushed={d} rows={d} last t={d} exit={d} yielded={}", .{ result.pushed_frames, ledger_len, owner.id, row.exit, row.outcome == .yielded });
                return .{ .resume_frame_motion = trace.entryPc(owner.code.anchor.pc) };
            },
            .prologue_fail => {
                // Arg types changed at some depth: the post-push re-entry
                // refused before touching regs. Leaf walk owns it.
                ts.dbg("pushed-descent prologue-fail: pushed={d} rows={d} last t={d}", .{ result.pushed_frames, ledger_len, owner.id });
                return .{ .resume_frame_motion = trace.entryPc(owner.code.anchor.pc) };
            },
            .seed_capacity_decline, .seed_mismatch_decline, .seed_hash_decline => {
                // The post-push seed prologue declined. Both resume the
                // leaf at pc 0 — the hash decline explicitly must not
                // take the entry activation's scalar tier-1a rerun.
                ts.dbg("pushed-descent seed-decline: pushed={d} rows={d} last t={d} kind={s}", .{ result.pushed_frames, ledger_len, owner.id, @tagName(row.kind) });
                return .{ .resume_frame_motion = trace.entryPc(owner.code.anchor.pc) };
            },
            // Doc 89 §6.17 P2: only an `inline_effects` one-shot restores
            // a record (an ordinary committed one merges every exit).
            .committed => {
                std.debug.assert(owner.code.inline_effects);
                std.debug.assert(result.exit_reason == .committed);
                std.debug.assert(result.snapshot_id >= 1 and result.snapshot_id <= owner.code.exit_snapshots.len);
                const snap = owner.code.exit_snapshots[result.snapshot_id - 1];
                const top_proto = self.frames[self.depth - 1].closure.proto;
                std.debug.assert(snap.frames_len == 0 and snap.register_count == top_proto.num_registers);
                std.debug.assert(snap.resume_pc < top_proto.code.len);
                ts.dbg("pushed-descent precise-resume: pushed={d} rows={d} trace={d} exit={d} resume={d} loop={} pre={}", .{ result.pushed_frames, ledger_len, owner.id, row.exit, snap.resume_pc, ts.dbgOn() and trace.anchorKind(owner.code.anchor.pc) == .loop, ts.dbgOn() and trace.TraceState.exitIsMergeCandidate(owner, row.exit) });
                ts.precise_resumes +|= 1;
                if (snap.resume_pc != trace.entryPc(owner.code.anchor.pc))
                    ts.onSideExitReceipt(owner, 0, row.exit, 0, .deferred, .entered);
                return .{ .resume_frame_motion = @intCast(snap.resume_pc) };
            },
            .raise => {
                std.debug.assert(owner.code.inline_effects);
                std.debug.assert(result.exit_reason == .raise);
                std.debug.assert(result.snapshot_id >= 1 and result.snapshot_id <= owner.code.exit_snapshots.len);
                const snap = owner.code.exit_snapshots[result.snapshot_id - 1];
                const top_proto = self.frames[self.depth - 1].closure.proto;
                std.debug.assert(snap.frames_len == 0 and snap.register_count == top_proto.num_registers);
                std.debug.assert(snap.resume_pc < top_proto.code.len);
                const err: Error = self.raisedError(result.runtime_error);
                ts.dbg("pushed-descent precise-error: pushed={d} rows={d} trace={d} exit={d} raise_pc={d}", .{ result.pushed_frames, ledger_len, owner.id, row.exit, snap.resume_pc });
                ts.precise_errors +|= 1;
                return .{ .raise_frame_motion_at = .{ .pc = @intCast(snap.resume_pc), .err = err } };
            },
            else => @panic("pushed descent: terminal row kind outside the head grammar"),
        }
    }

    /// Doc 54 P2: the row-free frame-motion consumer — the totals path of
    /// `consumePushedDescent`. A row-free episode's ledger is always
    /// empty-plus-final: zero intermediate rows (armed cross-page frame
    /// hops were taken row-free while the ledger was empty; P2-amendment
    /// rowless SIBLING hops — gate-approved one-shot→one-shot
    /// `.sibling_handoff` follows, at most one per committed motion —
    /// likewise; every other armed non-frame arm refused), and one final
    /// row whose owner is the page performing the final exit — NOT the
    /// entered trace. Entry
    /// identity for the A1 funnel is therefore the dispatcher's own `ct`
    /// (round-2 should-fix 6), and per-transition accounting comes from the
    /// bounded touched-slot drain instead of positional rows.
    fn consumeMotionTotals(
        self: *Vm,
        ct: *trace.Trace,
        result: trace_exec.ExecResult,
        proto: *const Proto,
    ) EntryDirective {
        const ts = &self.trace;
        if (result.ledger_len != 1) @panic("motion totals: ledger must be empty-plus-final");
        // Zero-work invariant (normative): one-shot frame pages never
        // advance the rbx iteration counter, and a row-free episode can
        // only ever run head/cont pages, so it commits zero back-edges.
        // Drained transition counts are transition counts — never
        // reinterpreted as completed iterations (`completed >= min_useful`
        // feeds steering, so conflating them would corrupt qualification).
        if (result.completed != 0) @panic("motion totals: nonzero iteration work in a frame-motion episode");
        const row = ts.ledger_scratch[0];
        const owner = ts.traceById(row.id) orelse @panic("motion totals: final row owner did not resolve");
        if (owner.code.anchor.proto != proto) @panic("motion totals: final row owner proto mismatch");
        if (!trace.isOneShotAnchor(owner.code.anchor.pc))
            @panic("motion totals: loop owner in a frame-motion episode");
        // A row-free episode's ledger holds at most this one row, so the
        // forced-yield cap can never have fired; the motion-refusal
        // redirect deliberately leaves outcome `.normal`.
        if (row.outcome != .normal) @panic("motion totals: yielded final row in a row-free episode");
        // Doc 44 D12a (A1) — verbatim the rows path's single evidence
        // funnel, keyed on the ENTERED trace.
        ts.noteHeadSiblingCompletion(.{ .proto = ct.code.anchor.proto, .pc = ct.code.anchor.pc, .proto_id = ct.code.anchor.proto_id }, ct.id);
        self.consumeHeadWalkFail(ct.id);
        // Bounded drain: walk the records this episode's row-free hits
        // published — O(distinct slots touched), ≤ `TOUCHED_CAP`, never a
        // registry scan (Rule #20). Per record, the drained count feeds the
        // link-hit diagnostics; per distinct OWNER (deduped below),
        // `accountTraceRun(owner, 0)` — zero work, the invariant asserted
        // above — and `accountCandidateCharge(.entered)` once, preserving
        // the rows path's one-shot intermediate semantics.
        const ctx = ts.registry.native_seed_ctx orelse @panic("motion totals: no seed ctx");
        std.debug.assert(ctx.touched_len >= 1 and ctx.touched_len <= trace.TOUCHED_CAP);
        const touched = ctx.touched[0..ctx.touched_len];
        for (touched, 0..) |addr, ti| {
            const rec: *const nativegen.LinkHitCounter = @ptrFromInt(addr);
            std.debug.assert(rec.gen == ctx.episode_gen);
            std.debug.assert(rec.count > 0);
            switch (@as(nativegen.LinkHitKind, @fromBackingInt(@intCast(rec.kind)))) {
                .ret_cont => ts.ret_cont_link_hits +|= rec.count,
                .call_head => ts.call_head_link_hits +|= rec.count,
                // Doc 56 Phase 5: exit-side cells are never followed
                // rowlessly, so their records are never published.
                .exit_side => @panic("motion totals: exit-side record published"),
                .sibling_handoff => {
                    // P2 amendment: rowless sibling records validate STRONGLY
                    // against the registry (immutable between episode start
                    // and this drain — no arm/disarm can run while native
                    // code executes). The record must be an ORDINARY cell of
                    // a compiled ONE-SHOT owner's counter array; anything
                    // else means a stray publication and is a bug.
                    const rec_owner = ts.traceById(rec.owner_id) orelse
                        @panic("motion totals: sibling record owner did not resolve");
                    if (!trace.isOneShotAnchor(rec_owner.code.anchor.pc))
                        @panic("motion totals: sibling record on a loop-page owner");
                    const oc = switch (rec_owner.native) {
                        .compiled => |*cc| cc,
                        else => @panic("motion totals: sibling record owner not compiled"),
                    };
                    const base = @intFromPtr(oc.link_hit_counters.ptr);
                    if (addr < base) @panic("motion totals: sibling record below owner counters");
                    const off = addr - base;
                    if (off % @sizeOf(nativegen.LinkHitCounter) != 0)
                        @panic("motion totals: sibling record misaligned in owner counters");
                    if (off / @sizeOf(nativegen.LinkHitCounter) >= rec_owner.code.instrs.len)
                        @panic("motion totals: sibling record outside the ordinary cells");
                    ts.sibling_link_hits +|= rec.count;
                },
            }
            var seen = false;
            for (touched[0..ti]) |prev_addr| {
                const prev: *const nativegen.LinkHitCounter = @ptrFromInt(prev_addr);
                if (prev.owner_id == rec.owner_id) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            const rec_owner = ts.traceById(rec.owner_id) orelse @panic("motion totals: drained owner did not resolve");
            ts.accountTraceRun(rec_owner, 0);
            trace.TraceState.accountCandidateCharge(rec_owner, .entered);
        }
        ts.dbg("motion totals: pushed={d} popped={d} slots={d} final t={d} kind={s}", .{ result.pushed_frames, result.popped_frames, ctx.touched_len, owner.id, @tagName(row.kind) });
        return self.consumeDescentTerminalRow(owner, row, result, 1);
    }

    /// Doc 44 D9: the quiet head episode — the full dispatcher episode
    /// reduced to what a head entry can actually reach when the quiet
    /// predicate holds. Every skipped call is proven no-op by a predicate
    /// line; every taken action is verbatim the full path's (byte-identical
    /// by construction, hashgate-pinned). The head result grammar is closed
    /// (D5/D8): terminal completion, seed capacity decline, or a zero
    /// exit / prologue-fail into the D8 sibling walk. `seed_hash_decline`
    /// is excluded at compile time (`has_hash_seed`), fusion/silent/ledger
    /// shapes by the empty arm registry.
    fn enterHeadNativeQuiet(
        self: *Vm,
        ct: *trace.Trace,
        nt: *const nativegen.CompiledTrace,
        closure: *const function.Closure,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
    ) EntryDirective {
        const ts = &self.trace;
        // Doc 63 §5.10: entry lease, as in `enterSelectedTrace`.
        ts.raiseLease();
        defer ts.lowerLease();
        // The `jfunc_head` §R1-5 bypass set already excluded every
        // observation/recording entry mode; assert rather than re-check.
        std.debug.assert(!ts.config.record_exec_log);
        std.debug.assert(!ts.isRecording());
        std.debug.assert(self.suspend_ctl == null and !self.record_safepoint_lines);
        // Doc 26 D1 tripwire, same as the full path.
        if (ct.code.requires_unicode_pin) std.debug.assert(self.unicode_version_pinned);
        ts.entries +%= 1;
        if (self.trace.glue) |g| self.glueArrive(g, ct);
        // Doc 22 §B.1: the native page seeds itself from this ctx.
        self.prepareNativeEpisode(closure, proto, base);
        ts.native_entries +%= 1;
        // Doc 84 §4.4: the raw result stays here. A pushed descent or a
        // fused burst is described by the frame fields and the ledger rows,
        // so those two decode it (`decodeQuiet`, what `runCapturingLedger`
        // did on every entry). Every other outcome is scalar and is read
        // from the raw fields below.
        var nr: nativegen.NativeResult = undefined;
        nt.enterQuiet(regs, &nr);
        if (std.debug.runtime_safety) ts.glue_probe.executed(ct, self.frames[self.depth - 1], nr.exit_instr, true);
        // What the predicate bought (no promoted sets ⇒ no silent state):
        std.debug.assert(nr.silent_active == 0);
        if (nr.pushed_frames > 0 or nr.ledger_len > 1) {
            const result = nt.decodeQuiet(&nr, &ts.ledger_scratch);
            // Doc 44 D11: a pushed descent — the native run changed the VM
            // frame stack, so it MUST branch before every other consumer
            // (they all reason against the ENTRY activation; the top frame
            // is now the descent's leaf). Pushes mutate no receipt state,
            // so the quiet predicate needed no new line.
            if (result.pushed_frames > 0) {
                ts.last_exit_instr = result.exit_instr;
                return self.consumePushedDescent(ct, result, proto);
            }
            // Doc 44 D10 (quiet v2): an armed `.sibling_handoff` slot fired
            // — the whole chain is described by the multi-row ledger; the
            // shared burst consumer owns validation, accounting, and
            // resumption. May set `pending_sibling_arm` / penalty state,
            // which correctly ends quietness for the NEXT entry.
            ts.last_exit_instr = result.exit_instr; // full-path diagnostic parity
            return self.consumeHeadBurst(ct, result, ts.ledger_scratch[0..result.ledger_len], proto);
        }
        const exit_reason: trace_exec.ExitReason = @fromBackingInt(@intCast(nr.exit_reason));
        const exit_instr = nr.exit_instr;
        if (std.debug.runtime_safety) {
            // The scalar fields read below are the ones the decode reports.
            var row: [1]trace_exec.LedgerEntry = undefined;
            const decoded = nt.decodeQuiet(&nr, &row);
            std.debug.assert(decoded.pushed_frames == 0 and decoded.ledger_len <= 1);
            std.debug.assert(decoded.exit_reason == exit_reason and decoded.exit_instr == exit_instr);
            std.debug.assert(decoded.final_trace_id == nr.final_trace_id and decoded.completed == nr.completed);
            std.debug.assert(decoded.local_completed == nt.localCompleted(&nr));
        }
        std.debug.assert(nr.final_trace_id == ct.id);
        std.debug.assert(exit_reason != .seed_hash_decline);
        if (exit_reason == .seed_capacity_decline) {
            // Verbatim the full path's handler: an entry-condition decline,
            // not a guard failure — no receipt, no `last_exit_instr`.
            ts.dbg("seed-capacity-decline: trace={d} anchor={d}", .{ ct.id, ct.code.anchor.pc });
            ts.seed_capacity_declines +|= 1;
            return .{ .next_candidate = .capacity };
        }
        if (exit_reason == .seed_mismatch_decline) {
            ts.dbg("seed-mismatch-decline: trace={d} anchor={d}", .{ ct.id, ct.code.anchor.pc });
            ts.seed_mismatch_declines +|= 1;
            return .{ .next_candidate = .mismatch };
        }
        if (exit_reason == .raise) {
            std.debug.assert(ct.code.inline_effects);
            std.debug.assert(nr.snapshot_id >= 1 and nr.snapshot_id <= ct.code.exit_snapshots.len);
            const snap = ct.code.exit_snapshots[nr.snapshot_id - 1];
            std.debug.assert(snap.frames_len == 0 and snap.register_count == proto.num_registers);
            std.debug.assert(snap.resume_pc < proto.code.len);
            const err: Error = self.raisedError(nr.runtime_error);
            ts.dbg("quiet precise-error: trace={d} exit={d} snap={d} raise_pc={d}", .{ ct.id, exit_instr, nr.snapshot_id, snap.resume_pc });
            ts.precise_errors +|= 1;
            return .{ .raise_at = .{ .pc = @intCast(snap.resume_pc), .err = err } };
        }
        // Doc 89 §6.17 P2: only an `inline_effects` one-shot restores a
        // record (an ordinary committed one merges every exit).
        if (exit_reason == .committed) {
            std.debug.assert(ct.code.inline_effects);
            std.debug.assert(nr.snapshot_id >= 1 and nr.snapshot_id <= ct.code.exit_snapshots.len);
            const snap = ct.code.exit_snapshots[nr.snapshot_id - 1];
            std.debug.assert(snap.frames_len == 0 and snap.register_count == proto.num_registers);
            std.debug.assert(snap.resume_pc < proto.code.len);
            ts.last_exit_instr = exit_instr;
            ts.dbg("quiet precise-resume: trace={d} exit={d} snap={d} resume_pc={d} loop={} pre={}", .{ ct.id, exit_instr, nr.snapshot_id, snap.resume_pc, ts.dbgOn() and trace.anchorKind(ct.code.anchor.pc) == .loop, ts.dbgOn() and trace.TraceState.exitIsMergeCandidate(ct, exit_instr) });
            ts.precise_resumes +|= 1;
            ts.onSideExitReceipt(ct, 0, exit_instr, 0, .deferred, .entered);
            if (snap.resume_pc == trace.entryPc(ct.code.anchor.pc)) return .{ .next_candidate = .unusable };
            return .{ .resume_tier0 = @intCast(snap.resume_pc) };
        }
        ts.last_exit_instr = exit_instr;
        if (exit_instr != std.math.maxInt(u32) and
            exit_instr < ct.code.instrs.len and
            ct.code.instrs[exit_instr].op == .terminal)
        {
            const term = ct.code.instrs[exit_instr];
            ts.dbg("terminal: trace={d} kind={d} resume={d}", .{ ct.id, term.a, term.aux });
            // `onSideExitReceipt(ct, 1, exit, 1, .deferred, .entered)` reduced
            // under the predicate: the while-probe rejects on op (terminal is
            // not `guard_true`), the region machine returns false
            // (`receiptInertFor`), and the legacy productive path's two map
            // removals no-op on empty maps — leaving exactly these two calls.
            // Doc 84 §4.3: the three notes after them test their own first
            // condition inline, so a completion with nothing to file, no
            // want to retire and no walk evidence makes no call.
            ts.accountTraceRun(ct, 1);
            trace.TraceState.accountCandidateCharge(ct, .entered);
            self.noteHostCallTerminal(term);
            // Doc 44 D8: a completion by a NON-source sibling retires a
            // standing head-sibling want.
            ts.noteHeadSiblingCompletion(.{ .proto = ct.code.anchor.proto, .pc = ct.code.anchor.pc, .proto_id = ct.code.anchor.proto_id }, ct.id);
            // Doc 44 D10: an earlier walk failer + this completion = one
            // handoff observation. May set `pending_sibling_arm`, which
            // correctly ends quietness for the NEXT entry (the arm needs
            // the full path's selection-sited `tryArmSiblingHandoff`).
            self.consumeHeadWalkFail(ct.id);
            return terminalDirective(term, false);
        }
        // Head guard-fail zero exit / prologue-fail — deopt to function entry.
        // The receipt calls are the REAL funnels, verbatim semantics: they
        // mutate penalty/want state, correctly ending quietness for
        // subsequent entries. `.next_candidate` feeds the D8 sibling walk.
        const local_done: usize = nt.localCompleted(&nr);
        ts.dbg("head zero-exit: trace={d} native={} reason={s} exit={d} completed={d}", .{ ct.id, true, @tagName(exit_reason), exit_instr, nr.completed });
        assertOneShotReplays(ct, exit_instr);
        // Doc 44 D10: a REAL guard deopt (never a prologue-fail — that says
        // nothing about the branch) records the walk-local handoff evidence.
        if (ts.head_walk_fail == null and exit_instr != std.math.maxInt(u32))
            ts.head_walk_fail = .{ .trace_id = ct.id, .exit_instr = exit_instr };
        // `noteTakenExit`'s first test, here: an entry refusal names no
        // exit (`maxInt`), so count it through the one-shot prologue-fail route
        // so polymorphic functions still record alternate specializations.
        if (exit_reason == .prologue_fail) {
            ts.noteOneShotPrologueFail(ct);
        } else if (exit_instr < ct.exit_counts.len) {
            ts.noteTakenExit(ct, exit_instr, local_done, .legacy);
        }
        ts.onSideExitReceipt(
            ct,
            local_done,
            exit_instr,
            local_done,
            .deferred,
            if (exit_reason == .prologue_fail) .entry_refusal else .entered,
        );
        return .{ .next_candidate = .unusable };
    }

    /// Doc 56 Phases 3–4: consume a direct `.exit_side` exit of `ct`, from
    /// tier-1a (`tier == .ir`) or a native exit adapter (`.native_only`).
    /// The executor already applied the earlier bytecodes' sunk stores and
    /// the exit snapshot, so `regs` is coherent at the exit's resume pc `P`
    /// and the run committed `result.completed` iterations plus the start of
    /// the interrupted one, which the child or tier-0 finishes from `P`.
    ///   1. Receipt: count the firing (a wanted exit may give up here) and
    ///      charge it as productive — `completed + 1`, the interrupted
    ///      iteration being committed forward, like a loop-done completion.
    ///   2. Chain into a `.link` continuation at `P`. One that runs to its
    ///      `.link` serves the exit: bind a wanted exit to it.
    ///   3. Otherwise resume tier-0 at `P`; a still-wanted exit first asks
    ///      for a continuation recording there (`maybeArmExitSide`), which
    ///      needs `.full` mode for the dispatch prologue to start it.
    fn consumeExitSide(
        self: *Vm,
        comptime mode: ExecMode,
        comptime tier: trace.ChainTier,
        ct: *trace.Trace,
        result: trace_exec.ExecResult,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        safe_to_arm: bool,
    ) EntryDirective {
        const ts = &self.trace;
        const ei = result.exit_instr;
        std.debug.assert(ct.exitSideAt(ei).materializes());
        const p = ct.code.exitResumePc(ei).?;
        ts.exit_side_hops +|= 1;
        if (tier == .native_only) ts.exit_side_native_hops +|= 1;
        ts.dbg("exit-side hop: trace={d} exit={d} state={s} tier={s} resume pc={d} completed={d}", .{ ct.id, ei, @tagName(ct.exitSideAt(ei)), @tagName(tier), p, result.completed });
        _ = ts.exitSideDirectReceipt(ct, ei, result.completed, if (tier == .native_only) .native_direct else .tier1a_direct);
        return self.routeExitSide(mode, tier, ct, result, proto, regs, base, safe_to_arm, true, 0);
    }

    /// Doc 56 Phase 5: an UNARMED exit adapter ended a replayed native
    /// ledger (`ChainResult.exit_side`). The replay already charged its row
    /// (region receipt and selection) and published `P` as the resume; the
    /// hot-exit count and the routing run here, after the walk, because
    /// routing can arm.
    fn consumeExitSideTerminal(
        self: *Vm,
        comptime mode: ExecMode,
        es: trace.ExitSideTerminal,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        safe_to_arm: bool,
    ) EntryDirective {
        const ts = &self.trace;
        std.debug.assert(es.trace.exitSideAt(es.exit).materializes());
        ts.dbg("exit-side hop: trace={d} exit={d} state={s} tier=native_ledger resume pc={d} done={d}", .{ es.trace.id, es.exit, @tagName(es.trace.exitSideAt(es.exit)), es.trace.code.exitResumePc(es.exit).?, es.done });
        ts.exitSideTerminalReceipt(es);
        return self.routeExitSide(mode, .native_only, es.trace, .{ .completed = es.done -| 1, .exit_instr = es.exit }, proto, regs, base, safe_to_arm, true, 0);
    }

    /// Doc 89 §6.15 item 4: whether committed exit `exit` of `owner` takes
    /// the exit-side resume action: an own-record exit that is wanted or
    /// attached. Its record left the slab coherent at `P` on whatever route
    /// it fired, so the action serves it there. The state test goes first:
    /// most committed exits are `.none` and pay nothing more.
    const committedRoutes = trace.TraceState.committedRoutes;

    /// Doc 89 §6.18 D3b: the one place a committed exit's frame motion
    /// becomes VM frames. Exit `exit` of `t` restored a record inside
    /// inlined calls: the slab holds every window, and `resume_pc` is a pc
    /// of the innermost one's proto. Push the record's frames above the
    /// frame the trace ran in (`entry_base`), as the tier-0 pushes the
    /// recording inlined did (`enterCallee`, `pushMetaFrame`), and resume
    /// tier 0 in the innermost.
    ///
    /// Every consumer comes here before anything reads `resume_pc` in the
    /// entry frame: the dispatcher's and the loop lane's committed arms, a
    /// chain's or ledger span's end (`resumeCommitted`), and the glue
    /// burst. Such an exit raises no want and arms nothing (D6).
    ///
    /// The closures come from the run's result (`stageExitFrames`). Until
    /// the last push they and the callee windows are unrooted, so nothing
    /// from the restore to here may allocate on the GC heap; Safe builds
    /// check the heap's allocation count. This allocates nothing at all.
    ///
    /// What it leaves to tier 0's own rules: each frame mints a fresh
    /// `call_seq` (D4), and no callee's head counter ticks (D5), as an
    /// inlined call never ticked one.
    fn pushExitFrames(self: *Vm, t: *const trace.Trace, exit: u32, entry_base: usize) EntryDirective {
        const code = &t.code;
        const si = code.instrs[exit].snap;
        const rec = &code.exit_snapshots[si - 1];
        // A raise never has frame motion: only `inline_effects` traces
        // raise, and their recording inlines no call.
        std.debug.assert(!code.inline_effects);
        std.debug.assert(rec.hasMotion());
        std.debug.assert(self.frames[self.depth - 1].closure.proto == code.anchor.proto);
        const directive: EntryDirective = if (rec.frames_len == 0)
            .{ .resume_frame_motion = rec.resume_pc }
        else blk: {
            std.debug.assert(self.trace.exit_frames.snapshot_id == si);
            self.trace.dbg("frame-restore: trace={d} exit={d} snap={d} frames={d} resume_pc={d}", .{ t.id, exit, si, rec.frames_len, rec.resume_pc });
            break :blk self.pushInlinedFrames(code.exit_frames[rec.frames_begin..][0..rec.frames_len], rec.resume_pc, entry_base);
        };
        // Only the consumer sees scratch above nreg. Never extend stack_top
        // or publish a new call sequence for a top-only exit.
        if (rec.top != 0) {
            const leaf = &self.frames[self.depth - 1];
            if (std.debug.runtime_safety) std.debug.assert(rec.validTop(leaf.closure.proto.code[rec.resume_pc]));
            self.setPendingTop(leaf.base + (rec.top - 1));
        }
        return directive;
    }

    /// Doc 89 §6.19 E7: `pushExitFrames` for a run that ended at framed
    /// anchor `pc`: the slab holds the anchor's entry state, which no
    /// trace's record names any more, and the staged closures are those of
    /// the exit that brought the run there.
    fn pushAnchorFrames(self: *Vm, pc: u32, entry_base: usize) EntryDirective {
        const ts = &self.trace;
        const entry = ts.frame_anchors.framesOf(pc);
        if (std.debug.runtime_safety)
            std.debug.assert(self.frames[self.depth - 1].closure.proto.id == ts.frame_anchors.rootProtoOf(pc));
        ts.dbg("frame-restore: anchor #{d} frames={d} resume_pc={d}", .{ trace.frameAnchorIndex(pc), entry.len, entry.leaf_pc });
        return self.pushInlinedFrames(entry.items(), entry.leaf_pc, entry_base);
    }

    /// The body `pushExitFrames` and `pushAnchorFrames` share: `frames` go
    /// up over the entry frame at `entry_base`, and tier 0 resumes at
    /// `resume_pc` in the innermost.
    noinline fn pushInlinedFrames(self: *Vm, frames: []const FrameRecord, resume_pc: u32, entry_base: usize) EntryDirective {
        const base = self.frames[self.depth - 1].base;
        std.debug.assert(base == entry_base);
        return self.installFrameImages(frames, resume_pc, entry_base, false);
    }

    /// Offsets are from the slab origin, not necessarily the current frame:
    /// a glue exit may have popped only part of its reserved caller chain.
    fn installFrameImages(self: *Vm, frames: []const FrameRecord, resume_pc: u32, entry_base: usize, comptime link: bool) EntryDirective {
        const ts = &self.trace;
        const closures = ts.exit_frames.closures[0..frames.len];
        const image_gen = ts.registry.entry_registry.image_gen;
        std.debug.assert(frames.len != 0);
        std.debug.assert(!self.reg_top_pending);
        if (std.debug.runtime_safety) {
            const top = &self.frames[self.depth - 1];
            std.debug.assert(top.base >= entry_base and !top.in_flight);
            if (!link) std.debug.assert(ts.exec_heap == null or ts.exit_frames.next_obj_id == self.heap.next_obj_id);
        }
        for (frames, closures) |*f, closure| {
            const cl = Closure.fromHeader(@ptrFromInt(closure));
            const cp = cl.proto;
            // The recorder guarded the callee and refuses a vararg one.
            std.debug.assert(cp.id == f.proto_id and !cp.is_vararg);
            const caller = &self.frames[self.depth - 1];
            if (std.debug.runtime_safety) self.assertExitCaller(caller, f);
            // One past a call; the pending instruction under `finish_op`.
            caller.pc = f.caller_pc;
            const finishes = switch (f.cont) {
                .none => false,
                .finish_op => true,
            };
            const protect: Protect = switch (f.protect) {
                .none => .none,
                .pcall => .pcall,
                .xpcall => .xpcall,
            };
            if (finishes) {
                self.heap.bumpHostEpoch();
            } else if (ts.glue) |g| {
                self.glueCall(g, f.caller_pc - 1, cp, protect != .none, false);
            }
            self.pushFrameImage(cl, cp.num_registers, entry_base + f.base_off, f.ret_dest, f.ret_count, 0, 0, self.closureCode(cl, cp), image_gen);
            if (link) ts.tickCallEntry();
            self.frames[self.depth - 1].ctl = .{
                .cont = if (finishes) .finish_op else .none,
                .phase = f.phase,
                .protect = protect,
            };
            if (finishes) {
                self.frames[self.depth - 1].close_span = f.ret_count;
                if (ts.glue) |g| self.glueMetaCall(g, cp);
                caller.in_flight = true;
            }
        }
        const leaf = &self.frames[self.depth - 1];
        std.debug.assert(resume_pc < leaf.closure.proto.code.len);
        if (std.debug.runtime_safety) {
            const extent = entry_base + frames[frames.len - 1].base_off + leaf.closure.proto.num_registers;
            std.debug.assert(self.stack_top == extent);
            // Doc 89 §6.19 E3: the pushed frames have run nothing, so no
            // open upvalue points into their windows; a side trace recorded
            // from here keeps their slots in SSA values.
            for (self.open_upvalues.items) |ou| std.debug.assert(ou.index < entry_base + frames[0].base_off or ou.index >= extent);
        }
        if (!link) {
            ts.frame_restore_exits +|= 1;
            ts.frame_restore_frames +|= frames.len;
        }
        return self.publishMotion(resume_pc);
    }

    fn publishMotion(self: *Vm, resume_pc: u32) EntryDirective {
        const ts = &self.trace;
        const leaf = &self.frames[self.depth - 1];
        leaf.pc = resume_pc;
        ts.setRegionContext(self.depth, leaf.call_seq);
        self.syncRegionCallerContext();
        // The dispatcher will publish again when it reloads the top frame.
        // Check here, before that reload can mask stale activation contexts.
        if (std.debug.runtime_safety) {
            const current = ts.region_policy.regionContext().?;
            std.debug.assert(current.depth == self.depth and current.call_seq == leaf.call_seq);
            if (ts.region_policy.callerContext()) |caller| {
                std.debug.assert(self.depth > 1 and caller.depth == self.depth - 1 and caller.call_seq == self.frames[self.depth - 2].call_seq);
            } else std.debug.assert(self.depth == 1);
        }
        return .{ .resume_frame_motion = resume_pc };
    }

    /// Doc 89 §6.19 E7: every child of framed anchor `pc` that a run was
    /// offered refused its entry. Count it on the anchor, push the frames,
    /// and at `hotexit` refusals have the path tier 0 takes from here
    /// recorded as one more child.
    fn refuseAtFramedAnchor(self: *Vm, pc: u32, proto: *const Proto, base: usize) EntryDirective {
        const ts = &self.trace;
        const anchor = ts.frame_anchors.stateOf(pc);
        anchor.refusals +|= 1;
        ts.framed_refusals +|= 1;
        const asked = anchor.refusals >= ts.config.hotexit and ts.requestFramedRecording(proto, pc, base);
        if (asked) anchor.refusals = 0;
        const d = self.pushAnchorFrames(pc, base);
        if (asked) ts.stampFramedRequest(self.frames[self.depth - 1].call_seq);
        return d;
    }

    /// Doc 89 §6.19 E7: a run ended with the slab coherent at framed anchor
    /// `pc`. When that was because `refused`, a child of it, failed its
    /// entry, offer the state to the anchor's other children first; when
    /// none takes it, that is one refusal (`refuseAtFramedAnchor`). A run
    /// the ledger cap or the silent budget stopped refused nothing, and
    /// neither did a capacity decline. `hops` as in `routeExitSide`.
    noinline fn resumeAtFramedAnchor(
        self: *Vm,
        comptime mode: ExecMode,
        comptime tier: trace.ChainTier,
        pc: u32,
        refused: ?*trace.Trace,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        safe_to_arm: bool,
        hops: u32,
    ) EntryDirective {
        const ts = &self.trace;
        const child = refused orelse return self.pushAnchorFrames(pc, base);
        std.debug.assert(child.code.anchor.pc == pc and child.code.anchor.proto == proto);
        const declines = ts.seed_capacity_declines;
        // `driveChain` reads the failed trace's exit only for materializations
        // other than this one, so any exit of `child` stands for its entry.
        const walked = if (hops + 1 < committed_route_hops)
            ts.driveChain(child, .{ .completed = 0, .exit_instr = 0 }, proto, regs, tier, .{ .at_resume_pc = pc }, &.{child}, safe_to_arm, self.unicode_version_pinned)
        else
            null;
        if (walked) |chain| {
            const rpc = chain.resume_pc orelse @panic("resumeAtFramedAnchor: a chain left no resume pc");
            const term = chain.committedExit();
            if (chain.linked_trace != null or term != null or rpc != pc) {
                ts.framed_sibling_serves +|= 1;
                if (term) |t| {
                    if (t.trace.code.anchor.proto == proto and committedRoutes(t.trace, t.exit)) {
                        ts.exit_side_committed_routes +|= 1;
                        ts.exit_side_committed_route_origins.getPtr(.routed).* +|= 1;
                        return self.routeExitSide(mode, tier, t.trace, .{ .completed = t.completed, .exit_instr = t.exit }, proto, regs, base, safe_to_arm, false, hops + 1);
                    }
                    if (t.hasMotion()) return self.pushExitFrames(t.trace, t.exit, base);
                }
                if (trace.isFramedAnchor(rpc))
                    return self.resumeAtFramedAnchor(mode, tier, rpc, chain.refusedChild(), proto, regs, base, safe_to_arm, hops + 1);
                return self.finishChainGlueExit(mode, tier, chain, proto, safe_to_arm, rpc);
            }
        }
        if (ts.seed_capacity_declines != declines) return self.pushAnchorFrames(pc, base);
        return self.refuseAtFramedAnchor(pc, proto, base);
    }

    /// Safe builds: a frame `pushExitFrames` suspends at a call has no open
    /// upvalue from the call's base up. The base is the register top, above
    /// every active local, and only locals are captured; the restore's
    /// liveness (`recordSlotLive`) relies on it.
    fn assertExitCaller(self: *const Vm, caller: *const CallFrame, f: *const FrameRecord) void {
        if (f.cont != .none) return;
        const call_a = f.ret_dest - @intFromBool(f.protect != .none);
        const lo = caller.base + call_a;
        const hi = caller.base + caller.closure.proto.num_registers;
        for (self.open_upvalues.items) |ou| std.debug.assert(ou.index < lo or ou.index >= hi);
    }

    /// Doc 89 §6.15 item 4: the resume action for committed exit `term`,
    /// whose record left the slab coherent at its resume pc, reached on a
    /// route that took no adapter (a chain, a burst, a ledger span, or a
    /// direct run without one). Null when the exit does not take the action
    /// (`committedRoutes`) or belongs to another frame's proto; the caller
    /// then resumes as before. Never an adapter attempt; without a published
    /// adapter, `routeExitSide` charges the run itself (review round 11).
    /// A record with frame motion (§6.18) that does not route is pushed.
    /// Inline: every committed firing asks, and almost every answer is the
    /// state test's no; only a routed exit pays the call.
    inline fn resumeCommitted(
        self: *Vm,
        comptime mode: ExecMode,
        comptime tier: trace.ChainTier,
        comptime origin: trace.CommittedRouteOrigin,
        term: trace.CommittedTerminal,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        safe_to_arm: bool,
    ) ?EntryDirective {
        if (!committedRoutes(term.trace, term.exit)) {
            if (term.hasMotion()) return self.pushExitFrames(term.trace, term.exit, base);
            return null;
        }
        if (term.trace.code.anchor.proto != proto) return null;
        return self.resumeCommittedRouted(mode, tier, origin, term, proto, regs, base, safe_to_arm);
    }

    /// The routed half of `resumeCommitted`, out of line. It always yields
    /// a directive: returning one, not an optional, keeps the inline gate's
    /// null path free of the optional's stack slot on every committed firing.
    noinline fn resumeCommittedRouted(
        self: *Vm,
        comptime mode: ExecMode,
        comptime tier: trace.ChainTier,
        comptime origin: trace.CommittedRouteOrigin,
        term: trace.CommittedTerminal,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        safe_to_arm: bool,
    ) EntryDirective {
        self.trace.exit_side_committed_routes +|= 1;
        self.trace.exit_side_committed_route_origins.getPtr(origin).* +|= 1;
        return self.routeExitSide(mode, tier, term.trace, .{ .completed = term.completed, .exit_instr = term.exit }, proto, regs, base, safe_to_arm, false, 0);
    }

    /// What a dispatcher chain that ended at `pc` owes before tier 0 may
    /// resume there: the resume action of the committed exit it ended in
    /// (doc 89 §6.15 item 4), or the frames `pc` stands inside
    /// (`leaveInlinedFrames`). Null when it owes neither.
    inline fn resumeChainEnd(
        self: *Vm,
        comptime mode: ExecMode,
        comptime tier: trace.ChainTier,
        chain: trace.ChainResult,
        pc: usize,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        safe_to_arm: bool,
    ) ?EntryDirective {
        if (chain.committedExit()) |term|
            return self.resumeCommitted(mode, tier, .chain, term, proto, regs, base, safe_to_arm);
        return self.leaveInlinedFrames(mode, tier, chain, pc, proto, regs, base, safe_to_arm);
    }

    /// Doc 89 §6.18, §6.19 E7: a dispatcher drain or chain that ended inside
    /// inlined calls, in a committed exit there or at a framed anchor
    /// (`pc`), needs their frames, or a trace that starts in them, before
    /// anything reads `pc` in the entry frame. Null when it ended elsewhere.
    /// Asked of the chain, not of the native result: a drain can carry on
    /// from the result's rows into a burst (`driveBurstCore`) whose own run
    /// then takes the framed exit, whatever reason the first run left with.
    inline fn leaveInlinedFrames(
        self: *Vm,
        comptime mode: ExecMode,
        comptime tier: trace.ChainTier,
        chain: trace.ChainResult,
        pc: usize,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        safe_to_arm: bool,
    ) ?EntryDirective {
        if (chain.committedExit()) |term| {
            if (!term.hasMotion()) return null;
            return self.resumeCommitted(mode, tier, .chain, term, proto, regs, base, safe_to_arm);
        }
        if (!trace.isFramedAnchor(@intCast(pc))) return null;
        return self.resumeAtFramedAnchor(mode, tier, @intCast(pc), chain.refusedChild(), proto, regs, base, safe_to_arm, 0);
    }

    /// Doc 89 §6.15 item 4: how many chained committed exits one routing
    /// serves in a row (`routeExitSide`) before tier 0 resumes. The bound
    /// of the burst cores' `max_hops`: tier 0 gets its safepoints back.
    const committed_route_hops = 8;

    /// Doc 56 Phase 5: the routing half of `consumeExitSide` — everything
    /// after the receipt. Also run for an exit whose unarmed adapter ended a
    /// replayed native ledger (`consumeExitSideTerminal`).
    ///   0. Doc 64 step 3: a loop root behind the `.loop` marker at `P` that
    ///      fits the slab serves the exit first (bind, arm, resume at `P`).
    ///   1. Chain into a `.link` continuation at `P`. One that runs to its
    ///      `.link` serves the exit: bind a wanted exit to it, and (native)
    ///      arm the adapter to jump straight into it next time.
    ///   2. Otherwise resume tier-0 at `P`; a still-wanted exit first asks
    ///      for a continuation recording there (`maybeArmExitSide`), which
    ///      needs `.full` mode for the dispatch prologue to start it.
    /// A LINKED chain without a resume pc resumes at the loop header, `ct`'s
    /// anchor (`ChainResult`'s convention: the `.link` closed the iteration
    /// there). A chain that did not link always publishes one under
    /// `.exit_side` materialization — the slab is coherent at `P` or later,
    /// never back at the header — so a missing pc there is a broken
    /// invariant, not a default.
    ///
    /// Doc 89 §6.15 item 4: this is also the resume action of a committed
    /// own-record exit reached on any route (`resumeCommitted`): serve at
    /// `P` (a root, entered directly at a raw header; glue; the
    /// continuations), and only when nothing serves, record. `attempt` is
    /// the firing's origin (`noteExitSideChain`). A chain that ends in
    /// another such committed exit is served in turn, up to
    /// `committed_route_hops`.
    fn routeExitSide(
        self: *Vm,
        comptime mode: ExecMode,
        comptime tier: trace.ChainTier,
        ct_in: *trace.Trace,
        result_in: trace_exec.ExecResult,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        safe_to_arm: bool,
        attempt_in: bool,
        /// Exits already served in this routing (`committed_route_hops`).
        hops_in: u32,
    ) EntryDirective {
        const ts = &self.trace;
        var ct = ct_in;
        var result = result_in;
        // Doc 89 §6.15 item 4: the firing's origin. Only the first exit can
        // be an attempt; a chained committed exit served below never is.
        var attempt = attempt_in;
        var hops: u32 = hops_in;
        while (true) : (hops += 1) {
            const ei = result.exit_instr;
            // Doc 89 §6.19 E8: a framed anchor's pc for an exit inside inlined
            // frames. Its children are walked at it like any other; tier 0
            // resumes behind it only through `pushAnchorFrames`.
            const p = ct.code.exitServePc(ei).?;
            const framed = trace.isFramedAnchor(p);
            const anchor_pc: usize = ct.code.anchor.pc;
            // The firing that gives the exit up resumes at `P` unserved:
            // nothing binds, enters or arms a `.gave_up` exit. A direct
            // firing (`attempt`) was charged by its receipt
            // (`noteTakenExit`), which may have given up. Doc 89 §6.15
            // item 4 (review round 11): without a published adapter, this
            // run of the resume action is the exit's attempt, charged here,
            // where it is offered; the `tryside`-th gives up.
            const offered = if (attempt) ct.exitSideAt(ei) != .gave_up else ts.chargeResumeAttempt(ct, ei);
            if (!offered) {
                if (framed) return self.pushAnchorFrames(p, base);
                if (mode == .full and self.runFastPath()) return .{ .switch_mode_at = p };
                return .{ .resume_tier0 = p };
            }
            std.debug.assert(ct.exitSideAt(ei).materializes());
            // Doc 64 §10 step 3 (3b): a loop root behind the `.loop` marker at
            // `P` whose entry types the slab satisfies serves the exit, ahead of
            // any continuation at `P`. Bind (and natively arm) the exit to it,
            // then resume tier-0 at `P`: the marker's entry patch enters the
            // root there, through its ordinary entry and entry checks.
            // Neither this nor the glue below for a framed exit: both are
            // entered in a frame of their own proto.
            if (if (framed) null else ts.exitSideRootServes(ct, ei, regs)) |root| {
                ts.exit_side_root_routes +|= 1;
                ts.noteExitSideChain(ct, ei, .served, attempt);
                ts.bindExitSide(ct, ei, .root, root);
                ts.setExitSideEntry(ct, ei, root);
                if (tier == .native_only) ts.armExitSide(ct, ei, root, safe_to_arm);
                // Doc 89 §6.15 item 4: a root anchored at a raw loop header
                // (a numeric `for` body) has no marker in front of it, so
                // tier 0 resuming at `P` would run a whole body before any
                // back-edge offers the root. Enter it now, through the
                // dispatcher's back-edge entry at its header, as the loop's
                // own back-edge would.
                if (root.code.anchor.pc == p) {
                    if (bytecode.loopExtentFor(proto, p)) |ext| {
                        ts.exit_side_root_entries +|= 1;
                        if (std.debug.runtime_safety) ts.witness.root_entry.directed = true;
                        return .{ .enter_loop_at = .{ .header = @intCast(p), .back_edge = ext.back_edge_pc } };
                    }
                }
                if (mode == .full and self.runFastPath()) return .{ .switch_mode_at = p };
                return .{ .resume_tier0 = p };
            }
            // Doc 87 Phase 5a: a `while`/`repeat`/generic-`for` exit that has no
            // enclosing back-edge and reaches `ret` is served by a Shape A glue
            // trace anchored at `p` (bound and armed on the exit-side cell).
            if (!framed and ct.code.isGlueSeed(ei)) {
                if (self.depth >= 2) {
                    if (self.selectRunnableGlue(proto, p, safe_to_arm, .typed)) |sel| {
                        ts.noteExitSideChain(ct, ei, .served, attempt);
                        ts.bindExitSide(ct, ei, .chain, sel.gct);
                        ts.setExitSideEntry(ct, ei, sel.gct);
                        if (tier == .native_only) {
                            ts.armExitSide(ct, ei, sel.gct, safe_to_arm);
                            ts.armGlueTerminalLink(sel.gct, safe_to_arm);
                        }
                        return self.execGlueFlushed(sel.gct, sel.slot_bound, proto, p);
                    }
                    if (ct.exitSideAt(ei) == .wanted or ct.exitSideAt(ei) == .attached) {
                        const src: ?trace.ExitKey = if (ct.exitSideAt(ei) == .wanted)
                            .{ .trace_id = ct.id, .exit_instr = ei }
                        else
                            null;
                        self.maybeArmGlueWithSrc(ct, ei, proto, src, .typed);
                        if (ts.pending_exit_anchor != null) {
                            if (mode == .fast) return .{ .switch_mode_at = p };
                            return .{ .resume_tier0 = p };
                        }
                    }
                }
                if (mode == .full and self.runFastPath()) return .{ .switch_mode_at = p };
                return .{ .resume_tier0 = p };
            }
            const declines = ts.seed_capacity_declines;
            const chained = ts.driveChain(ct, result, proto, regs, tier, .{ .at_resume_pc = p }, &.{}, safe_to_arm, self.unicode_version_pinned);
            // §4.8.3 R4: an attached exit whose chain keeps missing gives up;
            // doc 64 §10 step 2: a chain that ran into the end of an enclosing
            // loop is no miss.
            ts.noteExitSideChain(ct, ei, ts.exitSideChainOutcome(ct, ei, chained), attempt);
            if (chained) |chain| {
                // Doc 89 Phase 8: a committed candidate that made progress
                // served the exit like one that ran to its `.link`; its
                // committed record set the chain's resume pc.
                const served = chain.linked_trace orelse chain.committed_progress;
                if (served) |child| {
                    ts.exit_side_chains +|= 1;
                    ts.bindExitSide(ct, ei, .chain, child);
                    ts.setExitSideEntry(ct, ei, child);
                    if (tier == .native_only) ts.armExitSide(ct, ei, child, safe_to_arm);
                }
                // A LINKED chain without a resume pc resumes at the loop
                // header, `ct`'s anchor (`ChainResult`'s convention). One that
                // did not link always publishes one under `.exit_side`
                // materialization — the slab is coherent at `P` or later,
                // never back at the header — so a missing pc there is a broken
                // invariant, not a default.
                const rpc: usize = chain.resume_pc orelse if (served != null)
                    anchor_pc
                else
                    @panic("routeExitSide: an exit-side chain that did not link left no resume pc");
                // A chain that neither served this exit nor left `P` falls
                // through to its recording request below. A committed exit
                // inside inlined calls left it: its `rpc` is a pc of the
                // innermost frame's proto, not comparable with `P`.
                const left = served != null or rpc != p or
                    (if (chain.committedExit()) |term| term.hasMotion() else false);
                // Doc 89 §6.15 item 4: the chain ended in another committed
                // exit that takes the resume action: serve it here too, up to
                // `committed_route_hops` in a row.
                if (chain.committedExit()) |term| {
                    if (left and hops + 1 < committed_route_hops and
                        term.trace.code.anchor.proto == proto and committedRoutes(term.trace, term.exit))
                    {
                        ct = term.trace;
                        result = .{ .completed = term.completed, .exit_instr = term.exit };
                        attempt = false;
                        ts.exit_side_committed_routes +|= 1;
                        ts.exit_side_committed_route_origins.getPtr(.routed).* +|= 1;
                        continue;
                    }
                    // Doc 89 §6.18: unrouted, it needs its frames.
                    if (term.hasMotion()) return self.pushExitFrames(term.trace, term.exit, base);
                }
                // No continuation ran to its `.link` but one deopted before
                // it, resuming at `P` (its receipt charged): a wanted exit
                // records a sibling below. A native one can also deopt
                // through an armed handoff into a same-anchor sibling that
                // carries the run on elsewhere: honour the chain's resume,
                // and record nothing — tier-0 is no longer at `P`.
                if (left) {
                    if (trace.isFramedAnchor(@intCast(rpc)))
                        return self.resumeAtFramedAnchor(mode, tier, @intCast(rpc), chain.refusedChild(), proto, regs, base, safe_to_arm, hops + 1);
                    return self.finishChainGlueExit(mode, tier, chain, proto, safe_to_arm, rpc);
                }
            }
            if (framed) {
                if (ct.exitSideAt(ei) == .wanted) {
                    const asked = ts.requestExitSideRecording(ct, ei, proto, p, base);
                    const d = self.pushAnchorFrames(p, base);
                    if (asked) ts.stampFramedRequest(self.frames[self.depth - 1].call_seq);
                    return d;
                }
                // Attached, and no child took this state.
                if (ts.seed_capacity_declines != declines) return self.pushAnchorFrames(p, base);
                return self.refuseAtFramedAnchor(p, proto, base);
            }
            if (ct.exitSideAt(ei) == .wanted and ts.requestExitSideRecording(ct, ei, proto, p, base)) {
                if (mode == .fast) return .{ .switch_mode_at = p };
                return .{ .resume_tier0 = p };
            }
            if (mode == .full and self.runFastPath()) return .{ .switch_mode_at = p };
            return .{ .resume_tier0 = p };
        }
    }

    /// Trace stitching (doc 44): a `.terminal(call_interp)` completed; tier-0
    /// resumes AT the host call (`term.aux`) and performs it. File the
    /// continuation anchor after it, on the frame that runs the call.
    ///
    /// Doc 84 §4.3: the kind test is inline; any other terminal (a plain
    /// `ret`, the usual one) makes no call.
    inline fn noteHostCallTerminal(self: *Vm, term: trace.IrInstr) void {
        if (term.a != @backingInt(trace.trace_ir.TerminalKind.call_interp)) return;
        self.fileHostCallTerminal(term);
    }

    noinline fn fileHostCallTerminal(self: *Vm, term: trace.IrInstr) void {
        std.debug.assert(term.a == @backingInt(trace.trace_ir.TerminalKind.call_interp));
        const top = &self.frames[self.depth - 1];
        if (top.ctl.protect != .none) return;
        self.trace.onHostCallTerminal(top.closure.proto, @intCast(term.aux), top.base, top.call_seq, self.cachedCodeFor(top, top.closure.proto));
    }

    /// The outcomes of a NATIVE entry that end before the exit grammar
    /// (`consumeEntryResult`): a pushed descent, a silent burst, and a seed
    /// capacity decline. Returns the directive of the one that applies, or
    /// null when the result goes on to the exit grammar; a scalar result's
    /// provenance is settled by then (`driveDispatcherSilentResult`). The
    /// seed-hash decline is not here: its tier-1a rerun belongs to
    /// `enterSelectedTrace`. `pc_in` is the entry pc.
    inline fn consumeNativeEntryHead(
        self: *Vm,
        comptime mode: ExecMode,
        ct: *trace.Trace,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        pc_in: usize,
        wctx: *TrialWalkCtx,
        result: trace_exec.ExecResult,
        safe_to_arm: bool,
    ) ?EntryDirective {
        var pc = pc_in;
        // Doc 44 D11: a pushed descent — the native run changed the VM
        // frame stack, so it MUST branch before EVERY other consumer
        // below (silent drain, seed-decline handlers, D10 burst, scalar
        // heads): they all reason against the ENTRY activation, and a
        // pushed-descent ledger can be `len == 1` (round 5 change 3).
        if (result.pushed_frames > 0) {
            self.trace.last_exit_instr = result.exit_instr;
            const d = if (!trace.isOneShotAnchor(ct.code.anchor.pc))
                self.consumeGlueBurst(mode, ct, result, safe_to_arm)
            else
                self.consumePushedDescent(ct, result, proto);
            wctx.dead.retire(&self.trace);
            return d;
        }
        if ((result.ledger_len >= 2 and self.trace.ledgerTouchesGlue(result.ledger_len)) or
            (result.silent_active != 0 and ((result.ledger_len >= 1 and self.trace.ledgerTouchesGlue(result.ledger_len)) or self.trace.silentResultTouchesGlue(result))))
        {
            self.trace.last_exit_instr = result.exit_instr;
            const d = self.consumeGlueBurst(mode, ct, result, safe_to_arm);
            wctx.dead.retire(&self.trace);
            return d;
        }
        if (self.trace.driveDispatcherSilentResult(ct, result, proto, regs, safe_to_arm)) |chain| {
            if (chain.resume_pc) |resume_pc| pc = @intCast(resume_pc);
            // Doc 56 Phase 6 (§4.8.2 item 7): silence can end in a
            // reporting suffix whose last row is an UNARMED exit
            // adapter's (an unpromoted adapter takes its reporting
            // path under silence). The slab is coherent at `pc`, its
            // resume pc; route it exactly as the ledger branch does.
            if (chain.exitSide()) |es| {
                const d = self.consumeExitSideTerminal(mode, es, proto, regs, base, safe_to_arm);
                wctx.dead.retire(&self.trace);
                return d;
            }
            if (self.leaveInlinedFrames(mode, .native_only, chain, pc, proto, regs, base, safe_to_arm)) |d| {
                wctx.dead.retire(&self.trace);
                return d;
            }
            // Doc 89 Phase 4b: a silent burst that ended in a committed
            // root's exit; as the ledger branch below.
            if (result.exit_reason == .committed) {
                return self.resumeAfterCommittedSpan(mode, wctx, result, chain, proto, regs, base, safe_to_arm, @intCast(pc));
            }
            const armed_side = self.trace.consumeSideTraceWantAtResume(proto, @intCast(pc));
            const armed_cont = !armed_side and self.maybeArmContinuationAfterDispatcherBurst(result, proto, @intCast(pc));
            const armed_glue = !armed_side and !armed_cont and self.maybeArmGlueAfterDispatcherBurst(result, proto, safe_to_arm);
            wctx.dead.retire(&self.trace);
            if ((armed_side or armed_cont or armed_glue) and mode == .fast) {
                return .{ .switch_mode_at = pc };
            }
            return .{ .resume_tier0 = pc };
        }
        // Doc 22 §B.2: seed-decline dispatch. A seeded page's entry prologue
        // declined BEFORE its body ran (nothing committed, regs untouched at
        // this anchor). Neither decline charges a strike or feeds the receipt
        // funnel — the decline is an entry-condition mismatch, not a guard
        // failure. B-iv: these direct handlers own ONLY the scalar
        // `ledger_len <= 1` case (the directly-entered trace itself
        // declined). A FUSED span that reaches a seeded successor's
        // prologue stamps the same shared `exit_reason` but carries a
        // committed prefix in its multi-row ledger — it must flow to the
        // `driveDispatcherLedger` consumer below, whose replay walks the
        // prefix and applies the §B.2 fused-decline directive; rerunning
        // `ct` (the ENTERED trace, not the decliner) here would discard
        // that prefix.
        if (result.ledger_len <= 1 and result.exit_reason == .seed_capacity_decline) {
            // The native twin of `seedTraceInputs` returning `.capacity`: the
            // candidate itself is unusable at this depth.
            self.trace.dbg("seed-capacity-decline: trace={d} anchor={d}", .{ ct.id, ct.code.anchor.pc });
            self.trace.seed_capacity_declines +|= 1;
            return .{ .next_candidate = .capacity };
        }
        if (result.ledger_len <= 1 and result.exit_reason == .seed_mismatch_decline) {
            self.trace.dbg("seed-mismatch-decline: trace={d} anchor={d}", .{ ct.id, ct.code.anchor.pc });
            self.trace.seed_mismatch_declines +|= 1;
            return .{ .next_candidate = .mismatch };
        }
        return null;
    }

    fn enterSelectedTrace(
        self: *Vm,
        comptime mode: ExecMode,
        ct: *trace.Trace,
        closure: *const function.Closure,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        pc: usize,
        wctx: *TrialWalkCtx,
    ) EntryDirective {
        // Doc 63 §5.10: a retirement inside this entry (a collection in a
        // callback, or a blacklist retirement) only queues the record's
        // destruction until the lease is lowered after the last access.
        self.trace.raiseLease();
        defer self.trace.lowerLease();
        // Doc 63 §5.8: the entered trace is the borrow a traced host call
        // reads. Restored on every return, so a nested entry nests the borrow.
        const outer = self.trace.executing;
        self.trace.executing = ct;
        defer self.trace.executing = outer;
        // Doc 26 D1 tripwire: a trace carrying `supper`/`slower` can only have
        // committed after a successful tier-0 upper/lower pinned the session's
        // Unicode version, and the pin is monotone for this VM's lifetime — so
        // it MUST hold at every entry. (Patched native→native transfers have
        // no vm in reach; a pin that holds when their link is armed holds
        // forever after, so entry + arm coverage is complete.) Free in release.
        if (ct.code.requires_unicode_pin) std.debug.assert(self.unicode_version_pinned);
        // Doc 22 §B.2: resolve the native page BEFORE any VM-side seeding, so the
        // two seeding paths never both run (the dedup half of B-ii). A page whose
        // seed plan is non-empty seeds ITSELF in its entry prologue (via the
        // baked `NativeSeedCtx`), so a native entry passes the NARROW `regs` —
        // pointer-identical to the widened window (`frameWindow` slices the same
        // slab base; native code addresses slots by offset from the base pointers
        // and never reads the slice length). VM-side seeding remains for every
        // non-native run: exec-log, tier-1a (no page / hash-decline rerun).
        // Hoisting the lazy `nativeFor` compile above `seedTraceInputs`/
        // `tryArmSiblingHandoff` can complete a compile one entry earlier than
        // before — sound (arming choices steer tiers, never output) and verified
        // by the 8-mode gate.
        const native_page: ?*const nativegen.CompiledTrace =
            if (self.trace.config.native_codegen and !self.trace.config.record_exec_log)
                self.trace.nativeFor(ct)
            else
                null;
        // Cluster sub-lever 1: a trace that reaches a callee
        // through an upvalue/global carries synthetic entry
        // inputs. Seed each into the dead slab region above the
        // anchor window and widen the executor window to cover
        // them; an input-free trace reuses the narrow `regs`. A
        // capacity overflow declines the entry (run tier-0).
        // `native_eligible` is the H1 hash_cell out-flag; with the
        // native path now seeding itself it only ever accompanies a
        // run that is ALREADY tier-1a, so its value is no longer
        // consulted (the prologue's SEED_HASH_DECLINE is the native
        // twin of the downgrade it used to signal).
        var native_eligible = true;
        var trace_regs = if (native_page != null)
            regs
        else switch (self.seedTraceInputs(&ct.code, base, closure, proto, regs, &native_eligible)) {
            .ok => |w| w,
            .decline => |why| {
                switch (why) {
                    .capacity => self.trace.seed_capacity_declines +|= 1,
                    .mismatch => self.trace.seed_mismatch_declines +|= 1,
                    .unusable => {},
                }
                return .{ .next_candidate = why };
            },
        };
        // The entering trace's executor frame — pushed ONLY when the tier-1a
        // executor can actually run, i.e. no native page resolved
        // (`native_page == null` also covers exec-log, which forces the page
        // null above). A successful native entry touches the scratch nowhere:
        // not the executor, not the exec-log path, not the
        // `.ir_numeric_for_done` chain — every `buf` consumer below sits on a
        // road native cannot reach. Yet the unconditional push made the native
        // path pay the most for the discipline while using it least (+0.43%
        // scimark-fft, +0.59% scimark-lu by instruction count, at 1.0M/2.5M
        // entries). The one native road BACK onto the executor — the
        // seed-hash-decline downgrade — re-pushes at its rerun site below.
        //
        // The frame must stay valid for the whole block: `driveChain` is
        // handed this exact slice as the `.ir_numeric_for_done` payload and
        // pushes frames of its own on top, so the release is deferred on
        // `buf_live` rather than scoped to the `execute` call. The flag (not
        // the block structure, as before) is now what keeps the release off
        // the paths that never pushed — including every native return.
        // `values_mark` is taken only alongside a push; it is `undefined`
        // otherwise and the flag guard is what makes that sound.
        var values_mark: trace.TraceState.ValuesMark = undefined;
        var buf: []Value = &.{};
        var buf_live = false;
        if (native_page == null) {
            values_mark = self.trace.valuesMark();
            buf = self.trace.valuesPush(ct.code.instrs.len) catch
                return .{ .next_candidate = .unusable }; // OOM: skip this trace, try next
            buf_live = true;
        }
        {
            defer if (buf_live) self.trace.valuesRelease(values_mark);
            self.trace.entries +%= 1;
            if (self.trace.glue) |g| self.glueArrive(g, ct);
            // JIT coverage time attribution (gated): open the
            // trace-exec region. `last_hop_tsc` marks the first
            // hop's start; each `onSideExit` (per hop, inc. every
            // `driveChain` hop) charges its span to its OWN anchor
            // and advances the boundary — so per-anchor traced time
            // follows the hops, not the entry anchor. The `defer`
            // then re-stamps `last_event_tsc` (catching every exit,
            // incl. the productive `continue :outer` paths) so the
            // next tier-0 span's cycles start after the region and
            // don't count trace time. The prep between the back-edge
            // and here (seeding, scratch) falls into neither bucket
            // (residual "other"), not misattributed.
            if (self.trace.config.coverage) self.trace.last_hop_tsc = trace.readCycles();
            defer if (self.trace.config.coverage) {
                self.trace.last_event_tsc = trace.readCycles();
            };
            // Doc 22 §B.1: publish this activation into the seeding ctx once
            // per episode. This single funnel covers every consumer — the
            // direct-native run below (its seeded prologue, B-ii), the tier-1a
            // `driveChain` path (its seeding twin, B-iii), and patched entries
            // (`enterPatchedTrace` funnels through here too).
            self.prepareNativeEpisode(closure, proto, base);
            var ran_native = false;
            var ran_native_link_mode = false;
            // 2.3b-1 (doc 17): a `driveChain` burst may persistently
            // arm a `.link` slot only when no safepoint-line/suspend
            // recording is active — an mcode fusion collapses the
            // 8-hop observation boundary and would widen the blackout.
            // (record_exec_log already precludes the native path.)
            const safe_to_arm = self.suspend_ctl == null and !self.record_safepoint_lines;
            // 2.3c-0e (doc 17): disarm-on-unsafe. We're about to
            // (possibly) run native; if an observation/suspend/replay
            // window is active, first reset every patched slot to
            // `shared_exit` so no native→native handoff fires through it
            // and skips this dispatcher's safepoint/GC boundary. The
            // handoff then re-enters here and re-establishes the boundary.
            // Inert until 2.3c arms slots (empty registry → single length
            // check); load-bearing once the continuation↔inner cycle
            // closes in 2.3c-2. exec-log is not gated here: it takes the
            // non-native branch below, so no slot can fire under it.
            if (!safe_to_arm) self.trace.disarmAllLinks();
            // Part S (doc 17): the dispatcher has now SELECTED and
            // is about to ENTER `ct`. If a burst terminal recently
            // crossed the handoff threshold at a same-anchor
            // sibling's ordinary deopt exit, arm that exit to jump
            // straight here next time — the native compilation of
            // doc 16's coherent-anchor chain. Armed at the real
            // selection site precisely so the target is the trace
            // the deterministic dispatch actually runs, never a
            // hit-count guess made at receipt time.
            self.trace.tryArmSiblingHandoff(ct, safe_to_arm);
            self.trace.tryArmFrameLinks(ct, safe_to_arm);
            // Doc 56 Phase 3: every direct tier-1a run of `ct` (plain,
            // exec-log, seed-hash-decline rerun) honours its exit-side
            // state; a wanted/attached exit comes back `.exit_side`.
            // Doc 63 §5.8: a trace with host calls gets the shim bound to its record.
            const ir_ctx: irinterp.ExecCtx = .{
                .heap = self.heap,
                .exit_side = ct.exit_side,
                .host_call = if (ct.code.host_sites.len != 0) .{ .ctx = self, .record = ct, .run = &hostCallThunk } else null,
                .room = self.trace.exec_room,
            };
            var result = if (self.trace.config.record_exec_log) blk: {
                const rec = self.trace.execRecorderFor(ct.id) orelse break :blk irinterp.executeCtx(ir_ctx, &ct.code, trace_regs, buf);
                break :blk irinterp.executeTracedCtx(ir_ctx, rec, &ct.code, trace_regs, buf);
            } else blk: {
                // Doc 22 §B.2: `native_page` was resolved above (before VM-side
                // seeding); non-null implies native_codegen && !record_exec_log.
                if (native_page) |nt| {
                    ran_native = true;
                    self.trace.native_entries +%= 1;
                    // A page whose loop-done guard declined the linked flush
                    // (`CompiledTrace.linked_loop_done_ok`) ends that loop in
                    // an ordinary deopt even in link mode, and the chain
                    // below would then resume past the uncommitted final
                    // iteration: run it in ordinary mode.
                    ran_native_link_mode = nt.linked_loop_done_ok and self.trace.hasNativeLoopDoneLink(ct, proto);
                    // 2.3c-2d (D2a): capture the per-transition
                    // ledger, preserving the materialization mode
                    // (linked → `runLinkedLoopDoneCapturing`,
                    // ordinary → `runCapturingLedger`). Pre-2c-E
                    // `ct` never fuses forward, so this yields the
                    // SAME scalar `result` as the old non-capturing
                    // calls and the scalar/M1 consumer below reads
                    // only those fields — byte-identical; the
                    // `ledger_scratch` fill is inert until D2b
                    // activates the `ledger_len > 1` replay.
                    self.trace.prepareNativeEntry(); // B-3a direct-entry sweep hook
                    // Doc 56 Phase 4: the one native call that may take an
                    // exit adapter; its `.exit_side` result is consumed by
                    // the arm below, before any ledger replay.
                    const exit_side_ok = self.trace.exitSideNative();
                    break :blk if (ran_native_link_mode)
                        nt.runLinkedLoopDoneCapturingEntry(trace_regs, &self.trace.ledger_scratch, self.trace.silentStaging(), exit_side_ok)
                    else
                        nt.runCapturingLedgerEntry(trace_regs, &self.trace.ledger_scratch, self.trace.silentStaging(), exit_side_ok);
                }
                break :blk irinterp.executeCtx(ir_ctx, &ct.code, trace_regs, buf);
            };
            // Doc 89 §6.18: before a drain, which hands its end up without
            // this result.
            self.trace.stageExitFrames(&result);
            if (std.debug.runtime_safety) self.trace.glue_probe.executed(ct, self.frames[self.depth - 1], result.exit_instr, ran_native);
            if (std.debug.runtime_safety) self.trace.witness.root_entry.entered(ct, ownLaps(&self.trace, ct, result, ran_native));
            if (ran_native) {
                if (self.consumeNativeEntryHead(mode, ct, proto, regs, base, pc, wctx, result, safe_to_arm)) |d| return d;
            }
            if (ran_native and result.ledger_len <= 1 and
                result.exit_reason == .seed_hash_decline)
            {
                // The native twin of the pre-B-ii `native_eligible = false`
                // downgrade (H1): a hash_cell seed failed validation, so THIS
                // entry runs on tier-1a. The prologue's seeding twin already
                // wrote the slab (including the 0-bits cell slot); the VM-side
                // rerun below re-derives the identical state and widens the
                // window for tier-1a's synthetic slots. The tier-1a result then
                // feeds the FULL ordinary consumer grammar below with
                // `ran_native = false` — byte-identical to the old route (the
                // oracle side-exits at the same `guard_table`/`guard_hash`).
                self.trace.dbg("seed-hash-decline: trace={d} anchor={d} -> tier-1a rerun", .{ ct.id, ct.code.anchor.pc });
                self.trace.seed_hash_declines +|= 1;
                trace_regs = switch (self.seedTraceInputs(&ct.code, base, closure, proto, regs, &native_eligible)) {
                    .ok => |w| w,
                    .decline => |why| {
                        switch (why) {
                            .capacity => self.trace.seed_capacity_declines +|= 1,
                            .mismatch => self.trace.seed_mismatch_declines +|= 1,
                            .unusable => {},
                        }
                        return .{ .next_candidate = why };
                    },
                };
                // The downgrade is the one native road back onto the tier-1a
                // executor, and native entries skip the entry push above — so
                // take the frame here. The mark is fresh, not the entry's:
                // `values_mark` is `undefined` on this path, and retaking it is
                // also correct in itself (everything the native run's burst
                // machinery pushed above was released before we got here, so
                // the stack is back at its entry state).
                values_mark = self.trace.valuesMark();
                buf = self.trace.valuesPush(ct.code.instrs.len) catch
                    return .{ .next_candidate = .unusable }; // OOM: same skip as the entry push
                buf_live = true;
                result = irinterp.executeCtx(ir_ctx, &ct.code, trace_regs, buf);
                self.trace.stageExitFrames(&result);
                ran_native = false;
                ran_native_link_mode = false;
                if (std.debug.runtime_safety) self.trace.witness.root_entry.entered(ct, ownLaps(&self.trace, ct, result, false));
            }
            return @call(.always_inline, consumeEntryResult, .{ self, mode, ct, proto, regs, trace_regs, base, pc, wctx, result, ran_native, ran_native_link_mode, buf, safe_to_arm });
        }
    }

    /// Safe-build witness input (`RootEntryWitness.entered`): the whole
    /// laps `ct`'s own loop closed in the direct entry that returned
    /// `result`, before its first exit. Tier 1a runs one trace, so that is
    /// `completed`. A native entry may have fused onward: the first ledger
    /// row is `ct`'s first exit and carries the lap count there (0 for a
    /// refused prologue); with no ledger, the entry ended in `ct` itself.
    /// Behind a silent prefix the counts are cumulative over the whole set
    /// (`silent_cum`) and `ct`'s share is not recoverable, so the entry
    /// credits nothing: the witness may under-count, never over-count.
    pub fn ownLaps(ts: *const trace.TraceState, ct: *const trace.Trace, result: trace_exec.ExecResult, ran_native: bool) usize {
        if (!ran_native) return result.completed;
        if (result.silent_active != 0) return 0;
        if (result.ledger_len == 0) return if (result.final_trace_id == ct.id) result.completed else 0;
        const first = ts.ledger_scratch[0];
        return if (first.id == ct.id and first.kind != .prologue_fail) first.cum else 0;
    }

    /// Doc 89 D3: validate and account a `.committed` exit `exit_instr` of
    /// `ct` whose restore wrote record `snapshot_id` after `completed`
    /// iterations (`consumeEntryResult`'s arm, and the loop lane's lean
    /// committed arm), returning the record's resume pc and whether the
    /// exit now takes the exit-side resume action (`committedRoutes`, read
    /// after the receipt). Outlined: it must not perturb the codegen of the
    /// hot entry consumers it would otherwise inline into; the answer rides
    /// back with the pc so they need not read the exit's state again.
    noinline fn consumeCommittedExit(self: *Vm, ct: *trace.Trace, proto: *const Proto, exit_instr: u32, snapshot_id: u32, completed: usize) CommittedResume {
        std.debug.assert(ct.code.anchor.proto == proto);
        const p = self.trace.consumeCommittedExit(ct, exit_instr, snapshot_id, completed);
        const rec = &ct.code.exit_snapshots[snapshot_id - 1];
        // Doc 89 §6.18: neither a callee's pc nor a pending top can arm a
        // recording in the root. A top never routes to a side trace.
        if (rec.hasMotion()) return .{ .pc = p, .routes = rec.top == 0 and committedRoutes(ct, exit_instr), .motion = true, .framed = rec.frames_len != 0 };
        std.debug.assert(rec.register_count == proto.num_registers);
        // Doc 89 §6.15 item 4: an exit that takes the exit-side resume
        // action arms nothing here; the caller runs the action
        // (`resumeCommittedRouted`), which records only when nothing serves `P`.
        if (committedRoutes(ct, exit_instr)) return .{ .pc = p, .routes = true };
        // The caller resumes at the record's pc in `.full` when this armed a
        // recording, whose prologue starts it. For a numeric `for`, once
        // that trace exists the exit heats into the exit side's resume
        // action, which binds it (§6.15 item 8). A loop-done arms only on a
        // productive exit (`completed > 0`), the entry-replay arm's
        // contract (`maybeArmContinuation`): a loop that ends on the trip
        // it entered is usually the trace's first run, straight after
        // recording, when the state the post-loop code reads is still
        // being built (an array the calibration row has yet to grow).
        self.armAtCommittedResume(ct, exit_instr, proto, p, completed > 0);
        return .{ .pc = p, .routes = false };
    }

    /// `consumeCommittedExit`'s answer: the record's resume pc, whether the
    /// exit takes the exit-side resume action there, and whether the record
    /// needs frame motion (including a top alone). Only physical frames
    /// need their closures staged. Packed into
    /// one word, so it comes back in a register, not through a stack slot.
    const CommittedResume = packed struct(u64) { pc: u32, routes: bool, framed: bool = false, motion: bool = false, _: u29 = 0 };

    /// Doc 89 §6.13 (Phase 4): exit `exit` of committed `owner` restored its
    /// record and the slab is coherent at the record's resume pc `p`. Arm
    /// what tier 0 arms on reaching that pc after an entry-replay exit
    /// (`consumeEntryResult`'s productive arm): a numeric `for`'s post-loop
    /// continuation, else a Shape A glue recording at a glue seed — a
    /// numeric `for`'s loop-done, or a `while`/`repeat` test whose
    /// continuation returns (`isGlueSeed`). A recording starts from the
    /// slab as it stands, so glue arms only when its seed pc is `p`.
    ///
    /// Inline filter: this runs on every committed exit, and most exits
    /// (a `break`, a type guard) seed neither — two memoised fact bits
    /// decide that without a call frame.
    ///
    /// `productive`: the exit followed at least one whole trip (a
    /// dispatcher span always has); a numeric `for`'s loop-done arms
    /// nothing otherwise.
    inline fn armAtCommittedResume(self: *Vm, owner: *trace.Trace, exit: u32, proto: *const Proto, p: u32, productive: bool) void {
        const loop_done = owner.code.isNumericForLoopDoneGuard(exit);
        if (!loop_done and !owner.code.isGlueSeed(exit)) return;
        if (loop_done and !productive) return;
        self.armAtCommittedResumeSlow(owner, exit, loop_done, proto, p);
    }

    fn armAtCommittedResumeSlow(self: *Vm, owner: *trace.Trace, exit: u32, loop_done: bool, proto: *const Proto, p: u32) void {
        const ts = &self.trace;
        if (owner.code.anchor.proto != proto or exit >= owner.code.instrs.len) return;
        // Doc 89 §6.18 D6: an exit inside an inlined call arms nothing; its
        // consumers push its frames and return before they arm.
        std.debug.assert(owner.code.instrs[exit].snap == 0 or
            owner.code.exit_snapshots[owner.code.instrs[exit].snap - 1].frames_len == 0);
        if (loop_done) {
            // A committed loop-done restored its own post-loop record, so
            // the slab is coherent at `p`. A continuation already sitting
            // there is the exit side's to serve (§6.15 item 8: the exit
            // attaches on its own record); record one where none exists.
            ts.maybeArmContinuation(owner, exit, proto);
        }
        if (ts.pending_exit_anchor != null or !owner.code.isGlueSeed(exit)) return;
        const seed_pc: ?u32 = if (loop_done)
            trace.guardExitPc(owner.code.instrs[exit])
        else
            owner.code.exitResumePc(exit);
        if (seed_pc != p) return;
        self.maybeArmGlueHere(owner, exit, proto, .typed);
    }

    /// Doc 89 Phase 4b: a dispatcher span (ledger or silent suffix) ended
    /// in a committed root's exit; its walk (`consumeCommittedRow`) left
    /// the slab coherent at the record's pc `p`. Arm there what the direct
    /// committed arm arms (`armAtCommittedResume`) and resume in `.full`
    /// when that armed a recording, as the direct arm does.
    fn resumeAfterCommittedSpan(
        self: *Vm,
        comptime mode: ExecMode,
        wctx: *TrialWalkCtx,
        result: trace_exec.ExecResult,
        chain: trace.ChainResult,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        safe_to_arm: bool,
        p: u32,
    ) EntryDirective {
        const ts = &self.trace;
        std.debug.assert(result.ledger_len > 0);
        const last = ts.ledger_scratch[result.ledger_len - 1];
        std.debug.assert(last.kind == .committed);
        const owner = ts.traceById(last.id) orelse @panic("committed span: last row owner did not resolve");
        // Doc 89 §6.15 item 4: the exit-side resume action first.
        if (chain.committedExit()) |term| {
            std.debug.assert(term.trace == owner and term.exit == last.exit);
            if (self.resumeCommitted(mode, .native_only, .span, term, proto, regs, base, safe_to_arm)) |d| {
                wctx.dead.retire(ts);
                return d;
            }
        }
        self.armAtCommittedResume(owner, last.exit, proto, p, true);
        wctx.dead.retire(ts);
        if (ts.pending_exit_anchor != null) {
            if (mode == .fast) return .{ .switch_mode_at = p };
            return .{ .resume_tier0 = p };
        }
        if (mode == .full and self.runFastPath()) return .{ .switch_mode_at = p };
        return .{ .resume_tier0 = p };
    }

    /// The exit grammar of one trace entry: everything `enterSelectedTrace`
    /// does with a run's result once the outcomes that end before it are
    /// out of the way (`consumeNativeEntryHead`, and the seed-hash decline's
    /// tier-1a rerun). `result` is a native run's (`ran_native`, its ledger
    /// rows in `ledger_scratch`) or a tier-1a run's, whose value frame is
    /// `buf`. `pc_in` is the entry pc: where tier 0 resumes unless a chain
    /// or a snapshot says otherwise. The caller holds the entry lease and
    /// the `executing` borrow.
    ///
    /// Its own function so the loop lane, which runs the page itself, can
    /// hand over a result its lean arm does not take (`finishLoopLane`,
    /// doc 87 §5.6); `enterSelectedTrace` inlines it.
    /// `inline`: its one caller (`finishLoopLane`) runs it per native loop
    /// entry, and out of line it copies `ExecResult` by value on every one.
    inline fn consumeEntryResult(
        self: *Vm,
        comptime mode: ExecMode,
        ct: *trace.Trace,
        proto: *const Proto,
        regs: RegWindow,
        trace_regs: RegWindow,
        base: usize,
        pc_in: usize,
        wctx: *TrialWalkCtx,
        result: trace_exec.ExecResult,
        ran_native: bool,
        ran_native_link_mode: bool,
        buf: []Value,
        safe_to_arm: bool,
    ) EntryDirective {
        var pc = pc_in;
        if (ran_native) self.trace.dbgDumpBurst(ct, result);
        // B-2b: `tryArmSiblingHandoff` is entry-sited above,
        // before lazy native compilation. This post-receipt
        // safe point lets a provenance edge publish as soon as
        // that child has compiled even when the result is the
        // scalar (`ledger_len <= 1`) path. Multi-row receipts
        // also drain after replay; the exact-arm fast reject
        // makes the second call inert.
        self.trace.drainProvenanceArms(safe_to_arm);
        // Always record the exit instruction — useful for
        // per-guard PC debugging even on productive exits.
        self.trace.last_exit_instr = result.exit_instr;

        // P-B (doc 17): resolve the FINAL trace in the chain
        // from the id baked into the native exit stub. The
        // consumers below route through `final` — the trace that
        // performed the final native exit — which for a directly-
        // entered UNARMED trace is `ct`, but for an ARMED parent
        // whose slot fused into a child is the CHILD (a distinct
        // id ≠ ct.id). 2.3b-1 arms the first `.link` slot, so
        // `final == ct` no longer holds and its assert is dropped
        // (as this comment always promised: "dropped there").
        // Fail closed (2.3b-1): a native exit ALWAYS bakes a live
        // trace id (P-B), and under an ARMED slot that id can be a
        // fused child ≠ ct. Native resolution is therefore STRICT —
        // a null here means the baked id is missing/retired (the
        // dangling-link bug P-E guards against) and there is no safe
        // `ct` substitute (routing a child's exit through `ct`'s
        // instrs would misclassify the guard / resume PC). Panic
        // rather than silently fall back, in release builds too.
        // tier-1a never arms, so its `final` is unconditionally `ct`.
        // Doc 63 §5.10: the one exception is `ct` itself, retired by a
        // collection in a host call's callback: its id no longer
        // resolves, but its record outlives the lease, and a precise page
        // never links or fuses, so the final trace is the borrow.
        const resolved: ?*trace.Trace = self.trace.traceById(result.final_trace_id) orelse
            if (ct.doomed and result.final_trace_id == ct.id and ct.code.host_sites.len != 0) ct else null;
        const final: *trace.Trace = if (ran_native)
            (resolved orelse @panic("dispatcher: native final_trace_id did not resolve"))
        else
            ct;

        // Doc 44 D10: fused head burst. MUST precede the scalar terminal /
        // head-zero consumers below — they read only the TERMINAL body's
        // scalars and would silently mis-consume a multi-row head ledger,
        // dropping the intermediate rows' accounting and validation
        // (round 4's factual correction). Loop-anchor multi-row ledgers
        // still flow to `driveDispatcherLedger` further down.
        if (ran_native and result.ledger_len > 1 and
            trace.isOneShotAnchor(ct.code.anchor.pc))
        {
            const d = self.consumeHeadBurst(ct, result, self.trace.ledger_scratch[0..result.ledger_len], proto);
            wctx.dead.retire(&self.trace);
            return d;
        }

        // 2.3b-1 (doc 17): every EXIT consumer below routes
        // through `final` (the trace that performed the final
        // native exit), not `ct` (the trace we entered). With no
        // link armed yet they are the same object, so this is
        // byte-identical; once `driveChain` arms a `C.link →
        // I.linked_entry` handoff, a direct native run of the
        // continuation `C` can fuse straight into the inner root
        // `I` and return `final == I ≠ ct`, and the exit identity
        // (guard PC, resume, side-exit accounting) belongs to `I`.
        //
        // `local_done` is the FINAL trace's OWN committed count:
        // on the native path `result.local_completed`
        // (= completed − entry_rbx), which equals `completed` for
        // an un-fused run but is the child's local count once
        // fused (never the cumulative `rbx`); on the tier-1a path
        // `local_completed` is defaulted 0 and unused, so fall
        // back to `completed`. Every productivity/guard-failure
        // decision uses `local_done`; only chain-cumulative
        // resume accounting (inside `driveChain`) uses `completed`.
        const local_done: usize = if (ran_native) result.local_completed else result.completed;

        // 2c-E: native ONE-TRIP linked loop-done. A linked-mode
        // native entry commits its final-iteration snapshot at
        // the loop-done exit even when `local_completed == 0`
        // (a one-iteration inner: the loop-done guard fires
        // before any back-edge `rbx` increment) — regs ARE
        // coherent at the post-loop PC and one enclosing
        // iteration completed, exactly the event `replayLedger`
        // accounts as `onSideExit(I, max(local, 1))`. The scalar
        // zero path below would misread it as a failed entry
        // (guard-failure count + penalty + no chain). Recognize
        // it and route it through the PRODUCTIVE path with an
        // effective productivity of 1, passing the ORIGINAL
        // `result` to `driveChain` (real exit identity — the
        // chain classifies the loop-done itself; no fabricated
        // count). Native-only: tier-1a has NOT committed the
        // final iteration at this point (it still owes
        // `flushNumericForLoopDone`), so counting 1 there would
        // charge phantom progress. Bounds-check `exit_instr`
        // BEFORE the guard-shape probe (maxInt = prologue-fail).
        // Doc 44 P0: a `.terminal` exit is a COMPLETION of a head trace,
        // NOT a side exit — the φ writeback already published the end
        // state, and tier-0 resumes AT the still-unexecuted ret/self-call
        // (`terminal.aux`). It bypasses the entire exit-consumer grammar
        // below by design (review round 1: no strike, no hot-exit charge,
        // no side-trace want, no chain — those all reason about loop
        // anchors and would misread a straight-line completion with
        // `completed == 0` as a failed entry).
        if (result.exit_instr != std.math.maxInt(u32) and
            result.exit_instr < final.code.instrs.len and
            final.code.instrs[result.exit_instr].op == .terminal)
        {
            const term = final.code.instrs[result.exit_instr];
            self.trace.dbg("terminal: trace={d} kind={d} resume={d}", .{ final.id, term.a, term.aux });
            // A PRODUCTIVE receipt — the run completed the whole recorded
            // body, so it must both attribute coverage AND clear the
            // penalty/gate state (doc 31 D2 clear-on-productive; without
            // this, base-case zero exits would ratchet a gate the head's
            // successes could never un-earn — exactly the str_gmatch
            // starvation shape). One completed head run = one iteration.
            self.trace.onSideExitReceipt(final, 1, result.exit_instr, 1, .deferred, .entered);
            self.noteHostCallTerminal(term);
            // Doc 44 D8: a completion by a NON-source sibling retires a
            // standing head-sibling want (clear + DONE-latch the raising
            // exit) — the walk only reached this trace past the source's
            // zero exit, so the failing path is covered now.
            self.trace.noteHeadSiblingCompletion(.{ .proto = final.code.anchor.proto, .pc = final.code.anchor.pc, .proto_id = final.code.anchor.proto_id }, final.id);
            // Doc 44 D10: earlier walk failer + this completion = one
            // handoff observation on the failer's exit.
            self.consumeHeadWalkFail(final.id);
            wctx.dead.retire(&self.trace);
            return terminalDirective(term, false);
        }
        // Doc 45 D6: tier-1a PRECISE deopt. The executor already
        // materialized the failing op's per-bytecode snapshot into the
        // guest registers, so the ONLY sound continuation is tier-0 at
        // the snapshot's `resume_pc` — for every anchor kind (a precise
        // head/cont deopt bypasses the entry pc; a loop deopt bypasses
        // the anchor). Registers are MID-ITERATION state now: no sibling
        // trial (`.next_candidate` would enter a sibling on non-entry
        // regs), no chain, no continuation arm, no side-trace want
        // (`noteTakenExit` skipped — a want here would bucket an
        // entry-replay successor on a mid-body resume pc, D6's
        // mis-bucketed-fallthrough hazard). The ordinary receipt still
        // charges productivity/penalty so a thrashing precise anchor
        // gates and tier-0 takes it back. `final == ct` holds for BOTH
        // executors: a precise page never links/fuses, so a native
        // exit's baked final id is always the entered trace's own.
        // Doc 45 D5: a precise effect shim raised a runtime error — the
        // executor restored the failing op's snapshot (pre-instruction
        // registers; the iteration's earlier committed effects stand,
        // partial heap preserved) and the error is about to unwind, so
        // NO tiering accounting runs: no receipt, no strike, no
        // side-trace want, no chain/sibling continuation, no mode
        // switch. Validate exactly like the resume arm below, map the shim
        // status to the guest error, and hand the raise directive up —
        // the consumer parks the error at the snapshot's pc without
        // re-executing the bytecode (execute-once, never an OOM retry).
        // Doc 45 D6: the native executor produces both precise reasons
        // now (per-snapshot materializers restored the window before the
        // exit), so these arms validate rather than assume tier-1a.
        if (result.exit_reason == .raise) {
            // Doc 45 D6: BOTH executors produce this reason now. A precise
            // page never links/fuses (arm-side prohibitions), so the
            // native final id must resolve to the entered trace itself,
            // with a single terminal non-yielded ledger row whose kind
            // agrees with the reason, and no silent/frame-motion state.
            std.debug.assert(final == ct);
            if (ran_native) {
                std.debug.assert(result.ledger_len == 1);
                std.debug.assert(result.silent_active == 0);
                std.debug.assert(result.pushed_frames == 0 and result.popped_frames == 0);
                std.debug.assert(self.trace.ledger_scratch[0].kind == .raise);
                std.debug.assert(self.trace.ledger_scratch[0].outcome == .normal);
                std.debug.assert(self.trace.ledger_scratch[0].id == result.final_trace_id);
                std.debug.assert(self.trace.ledger_scratch[0].exit == result.exit_instr);
            }
            std.debug.assert(ct.code.inline_effects);
            std.debug.assert(result.snapshot_id >= 1 and result.snapshot_id <= ct.code.exit_snapshots.len);
            std.debug.assert(result.activation_base == 0 and result.activation_depth == 0);
            const snap = ct.code.exit_snapshots[result.snapshot_id - 1];
            std.debug.assert(snap.frames_len == 0 and snap.register_count == proto.num_registers);
            std.debug.assert(snap.resume_pc < proto.code.len);
            self.trace.dbg("precise-error raw: trace={d} native={} exit={d} snap={d} status={d}", .{ ct.id, ran_native, result.exit_instr, result.snapshot_id, result.runtime_error });
            // `.ok` cannot reach here: the executor sets `runtime_error`
            // only on failure. Today only `tnew` and the string helpers
            // fail (`out_of_memory`); doc 63's host call adds the rest.
            const err: Error = self.raisedError(result.runtime_error);
            self.trace.dbg("precise-error: trace={d} exit={d} snap={d} raise_pc={d} status={d}", .{ ct.id, result.exit_instr, result.snapshot_id, snap.resume_pc, result.runtime_error });
            self.trace.precise_errors +|= 1;
            wctx.dead.retire(&self.trace);
            return .{ .raise_at = .{ .pc = @intCast(snap.resume_pc), .err = err } };
        }
        // Doc 89 §6.17 P2: the `inline_effects` branch of the committed
        // reason, tested before the ordinary committed arm below
        // (`consumeCommittedExit` is never reached for such a trace: its
        // records can have zero work, and no child serves its exits).
        if (result.exit_reason == .committed and ct.code.inline_effects) {
            // Doc 45 D6: both executors — same validation grammar as the
            // `.raise` arm above.
            std.debug.assert(final == ct);
            if (ran_native) {
                std.debug.assert(result.ledger_len == 1);
                std.debug.assert(result.silent_active == 0);
                std.debug.assert(result.pushed_frames == 0 and result.popped_frames == 0);
                std.debug.assert(self.trace.ledger_scratch[0].kind == .committed);
                std.debug.assert(self.trace.ledger_scratch[0].outcome == .normal);
                std.debug.assert(self.trace.ledger_scratch[0].id == result.final_trace_id);
                std.debug.assert(self.trace.ledger_scratch[0].exit == result.exit_instr);
            }
            std.debug.assert(result.activation_base == 0 and result.activation_depth == 0);
            // D6 dispatcher validation — internal invariant failures,
            // never a replay fallback.
            std.debug.assert(result.snapshot_id >= 1 and result.snapshot_id <= ct.code.exit_snapshots.len);
            const snap = ct.code.exit_snapshots[result.snapshot_id - 1];
            std.debug.assert(snap.frames_len == 0 and snap.register_count == proto.num_registers);
            std.debug.assert(snap.resume_pc < proto.code.len);
            const done: usize = result.completed;
            self.trace.dbg("precise-resume: trace={d} exit={d} snap={d} resume_pc={d} completed={d} loop={} pre={}", .{ ct.id, result.exit_instr, result.snapshot_id, snap.resume_pc, done, self.trace.dbgOn() and trace.anchorKind(ct.code.anchor.pc) == .loop, self.trace.dbgOn() and trace.TraceState.exitIsMergeCandidate(ct, result.exit_instr) });
            self.trace.precise_resumes +|= 1;
            self.trace.onSideExitReceipt(ct, done, result.exit_instr, done, .deferred, .entered);
            // Doc 63 §5.9: a `guard_native` exit whose native has
            // disturbed retires the trace (logically; the entry lease
            // defers the physical half), so it stops paying an entry and
            // an exit per iteration. The re-recording declines the native.
            if (nativeBlacklisted(ct, result.exit_instr) and !wctx.dead.full() and !wctx.dead.has(ct)) {
                self.trace.dbg("host-blacklist: trace={d} exit={d}", .{ ct.id, result.exit_instr });
                self.trace.host_blacklists +|= 1;
                wctx.dead.add(ct);
            } else if (done == 0 and result.exit_instr < ct.code.instrs.len and
                ct.code.instrs[result.exit_instr].op == .guard_lane and
                !wctx.dead.full() and !wctx.dead.has(ct))
            {
                // Precise traces have no side-trace wants to grow past a
                // widened array lane (mirroring the `laneWidenedPast` eviction
                // below for prologue exits). A zero-progress `guard_lane`
                // precise-resume retires the stale-lane trace so the anchor
                // re-records at the wider lane.
                self.trace.dbg("precise-lane-evict: trace={d} exit={d}", .{ ct.id, result.exit_instr });
                wctx.dead.add(ct);
            }
            wctx.dead.retire(&self.trace);
            if (trace.isOneShotAnchor(ct.code.anchor.pc) and
                snap.resume_pc == trace.entryPc(ct.code.anchor.pc))
                return .{ .next_candidate = .unusable };
            if (mode == .full and self.runFastPath()) {
                return .{ .switch_mode_at = @intCast(snap.resume_pc) };
            }
            return .{ .resume_tier0 = @intCast(snap.resume_pc) };
        }
        // Doc 89 D3 (Phase 1): a committed exit with work past the
        // iteration start. The executor applied the exit's deferred stores
        // and wrote its record, so the slab is coherent at the record's
        // `resume_pc` P, mid-iteration: no sibling trial, no anchor chain,
        // no prime-side arm. A numeric `for`'s loop-done exit arms its
        // post-loop continuation or glue at P (doc 89 Phase 4,
        // `consumeCommittedExit`). The exit still counts toward hotness
        // (`noteTakenExit`, which may make an attachable exit wanted, after
        // which doc 56's `.exit_side` flow above serves it), and its receipt
        // charges completed iterations plus the exit's work (§6.7).
        // Doc 89 §6.2 (Phase 2): natively, the page's exit tail appended
        // its `.committed` row and `restoreExit` wrote the record. This arm
        // owns the entered trace's own exit (the only row). Since Phase 4b
        // an armed link can fuse into a committed root, so a longer ledger
        // ending in a committed row replays its prefix through
        // `driveDispatcherLedger` below.
        if (result.exit_reason == .committed and (!ran_native or result.ledger_len <= 1)) {
            std.debug.assert(final == ct);
            // §6.16 R2: no exit of an ordinary one-shot trace restores a
            // record; a one-shot trace that does is `inline_effects`, and
            // took the arm above.
            std.debug.assert(!ct.code.inline_effects and !trace.isOneShotAnchor(ct.code.anchor.pc));
            if (ran_native) {
                std.debug.assert(result.ledger_len == 1);
                std.debug.assert(result.silent_active == 0);
                std.debug.assert(result.pushed_frames == 0 and result.popped_frames == 0);
                std.debug.assert(self.trace.ledger_scratch[0].kind == .committed);
                std.debug.assert(self.trace.ledger_scratch[0].outcome == .normal);
                std.debug.assert(self.trace.ledger_scratch[0].id == result.final_trace_id);
                std.debug.assert(self.trace.ledger_scratch[0].exit == result.exit_instr);
            }
            // `local_done`, not the raw `result.completed`: a peeled native
            // page's run-once iteration is counted only by `localCompleted`.
            const committed = self.consumeCommittedExit(ct, proto, result.exit_instr, result.snapshot_id, local_done);
            const resume_pc = committed.pc;
            // Restore frames and/or the pending top before retirement.
            if (committed.motion and !committed.routes) {
                const d = self.pushExitFrames(ct, result.exit_instr, base);
                wctx.dead.retire(&self.trace);
                return d;
            }
            // Doc 89 §6.15 item 4: an own-record exit that is wanted or
            // attached and took no adapter (the firing that made it wanted,
            // or a native page without one) takes the exit-side resume
            // action: serve `P`, else record there.
            if (committed.routes) {
                const term: trace.CommittedTerminal = .{ .trace = ct, .exit = result.exit_instr, .completed = local_done };
                const d = if (ran_native)
                    self.resumeCommittedRouted(mode, .native_only, .direct, term, proto, trace_regs, base, safe_to_arm)
                else
                    self.resumeCommittedRouted(mode, .ir, .direct, term, proto, trace_regs, base, safe_to_arm);
                wctx.dead.retire(&self.trace);
                return d;
            }
            wctx.dead.retire(&self.trace);
            // A recording armed at `resume_pc` starts from a `.full` prologue.
            if (self.trace.pending_exit_anchor != null) {
                if (mode == .fast) return .{ .switch_mode_at = resume_pc };
                return .{ .resume_tier0 = resume_pc };
            }
            if (mode == .full and self.runFastPath()) {
                return .{ .switch_mode_at = resume_pc };
            }
            return .{ .resume_tier0 = resume_pc };
        }
        // Doc 56 Phases 3–4: an exit-side exit (tier-1a, or a native exit
        // adapter). The slab is coherent at the exit's resume pc, so none
        // of the anchor-coherent grammar below applies (no sibling trial,
        // no anchor chain, no deopt replay). This arm owns only the
        // scalar case, the entered trace's own adapter as the only row
        // (doc 56 Phase 5): a longer native ledger ending in an adapter
        // row (a yield at the adapter, or an unarmed exit reached after
        // chained rows) must replay its prefix, so it flows to
        // `driveDispatcherLedger` below.
        if (result.exit_reason == .exit_side and (!ran_native or result.ledger_len <= 1)) {
            std.debug.assert(final == ct);
            if (ran_native) std.debug.assert(result.ledger_len == 1 and
                self.trace.ledger_scratch[0].kind == .exit_side and
                self.trace.ledger_scratch[0].id == ct.id and
                result.local_completed == result.completed);
            const d = if (ran_native)
                self.consumeExitSide(mode, .native_only, ct, result, proto, trace_regs, base, safe_to_arm)
            else
                self.consumeExitSide(mode, .ir, ct, result, proto, trace_regs, base, safe_to_arm);
            wctx.dead.retire(&self.trace);
            return d;
        }
        // Doc 44 P0/D12b: a one-shot trace's (head or cont) guard-fail
        // exit — deopt to its entry pc (regs untouched since entry). The
        // loop-anchor grammar below (hot-exit wants, continuations,
        // prime sides, chains) reasons about back-edge anchors; none of
        // it applies to a sentinel/tagged anchor, and `noteTakenExit`'s
        // side-trace want would only UNPATCH the sole entry. Charge the
        // ordinary zero receipt — the thrash gate stays live, so a
        // one-shot page that keeps failing its guards still retires —
        // and fall to `.next_candidate`: the patch arm then runs the
        // canonical instruction (returning `.resume_tier0(entry)` here
        // would re-dispatch the patch and spin).
        if (trace.isOneShotAnchor(final.code.anchor.pc)) {
            self.trace.dbg("head zero-exit: trace={d} native={} reason={s} exit={d} completed={d}", .{ final.id, ran_native, @tagName(result.exit_reason), result.exit_instr, result.completed });
            assertOneShotReplays(final, result.exit_instr);
            // Doc 44 D10: a REAL native guard deopt records the walk-local
            // handoff evidence (native-only, matching Part S — evidence
            // from a tier-1a run would memo-reject on the uncompiled
            // parent; prologue-fail carries no branch information).
            if (self.trace.head_walk_fail == null and ran_native and result.exit_instr != std.math.maxInt(u32))
                self.trace.head_walk_fail = .{ .trace_id = final.id, .exit_instr = result.exit_instr };
            // Doc 44 D8: head guard fails DO accrue hot-exit hotness now —
            // `noteTakenExit`'s head route raises the sibling want without
            // ever unpatching (the pc-0 patch is the sole entry). A
            // prologue-fail exit (`exit_instr == maxInt`) is bounds-refused
            // inside, exactly like the loop arms.
            if (result.exit_reason == .prologue_fail) {
                self.trace.noteOneShotPrologueFail(final);
            } else {
                self.trace.noteTakenExit(final, result.exit_instr, local_done, .legacy);
            }
            self.trace.onSideExitReceipt(
                final,
                local_done,
                result.exit_instr,
                local_done,
                .deferred,
                if (result.exit_reason == .prologue_fail) .entry_refusal else .entered,
            );
            wctx.dead.retire(&self.trace);
            return .{ .next_candidate = .unusable };
        }
        // Doc 45 D6: a PRECISE loop trace's remaining `.normal` exits are
        // ENTRY failures (`IrInstr.snap == 0`: ops ahead of the first
        // bytecode's boundary, so a fail here is iteration-entry coherent:
        // regs untouched since the last φ flush). The ordinary ENTRY contract
        // applies, minus everything D6 suppresses for precise pages — no
        // side-trace wants (`noteTakenExit` below is skipped), no
        // continuation arms, no prime sides, no chains. (It does take
        // the widen-eviction probe, below.) Productive → receipt + tier-0 at the
        // anchor (`pc` is unadvanced here); zero → penalty receipt +
        // next candidate (regs entry-coherent, so the sibling trial walk
        // stays sound). One-shot precise prologue exits took the head
        // zero-exit arm above — same entry contract, same soundness.
        if (ct.code.inline_effects) {
            std.debug.assert(final == ct);
            if (ran_native) {
                // Doc 45 D6: a NATIVE precise page's remaining exits are
                // the hoisted-guard `.prologue_fail` (pre-entry, regs
                // untouched) and the back-edge interrupt poll (`.normal`
                // with no guard identity, through the ordinary
                // carried-home flush: iteration-entry coherent, exactly
                // this arm's contract, even after completed iterations).
                // Every body exit names a record (doc 89 §6.17 P3 made
                // the `guard_gc` lazy, so its snap==0 `.normal` exit is
                // gone, and lowering refuses any other unmerged exit
                // without one). Single terminal non-yielded row, no
                // silent/frame motion.
                std.debug.assert(result.exit_reason == .prologue_fail or
                    (result.exit_reason == .normal and result.exit_instr == std.math.maxInt(u32)));
                std.debug.assert(result.ledger_len == 1);
                std.debug.assert(result.silent_active == 0);
                std.debug.assert(result.pushed_frames == 0 and result.popped_frames == 0);
            }
            self.trace.dbg("precise prologue-exit: trace={d} exit={d} completed={d}", .{ ct.id, result.exit_instr, local_done });
            self.trace.onSideExitReceipt(ct, local_done, result.exit_instr, local_done, .deferred, .entered);
            // Widen-eviction, as for an ordinary zero exit below: a
            // precise trace has no side traces to grow past a lane its
            // array widened beyond, so without it the trace fails its
            // entry check until the anchor gates, and never re-records.
            // Zero iterations only: the regs are then entry-coherent.
            if (local_done == 0 and !wctx.dead.full() and !wctx.dead.has(ct) and self.trace.laneWidenedPast(ct, regs)) {
                wctx.dead.add(ct);
            }
            wctx.dead.retire(&self.trace);
            if (local_done > 0) {
                if (mode == .full and self.runFastPath()) {
                    return .{ .switch_mode_at = pc };
                }
                return .{ .resume_tier0 = pc };
            }
            return .{ .next_candidate = .unusable };
        }
        if (ran_native) self.trace.dbg("receipt: pc={d} t={d} link_mode={} local={d} exit={d} ledger_len={d} completed={d}", .{ ct.code.anchor.pc, ct.id, ran_native_link_mode, local_done, result.exit_instr, result.ledger_len, result.completed });
        const linked_one_trip = ran_native and ran_native_link_mode and
            local_done == 0 and
            result.exit_reason == .normal and
            result.exit_instr != std.math.maxInt(u32) and
            result.exit_instr < final.code.instrs.len and
            trace.isLoopDoneGuardIndex(final, result.exit_instr);

        // 2.3c-1 (M1 half-fusion, doc 17): fused top-level
        // `.link` consumer. When `driveChain` armed `ct`'s
        // source-branch guard slot → a prime-side ramp's
        // `ordinary_entry`, a native run of `ct` (the skip
        // trace) can fuse straight into that ramp under the
        // shared frame: skip commits its composites, hits the
        // armed guard, jumps into the ramp, which runs to its
        // `.link` terminal committing ZERO of its OWN
        // iterations. The receipt is then `final = ramp`,
        // `result.completed == entry_rbx ==` skip's own count
        // (so `local_done == 0`), and regs are coherent at the
        // ramp's INNER-loop PC — NOT the outer header. The plain
        // dispatcher below would misread `local_done == 0` as a
        // skip zero-exit, call `onSideExit(final, 0)`, and drive
        // `.ordinary_header` off `final.code.anchor.pc` (the outer
        // header) — a semantic misresume from the wrong coherent
        // PC (doc 17 §Increment 2.3c). Through 2.3c-1 a bespoke
        // scalar recognizer (armed-edge provenance) handled it
        // here; 2.3c-2d folds that steering into `replayLedger`.
        //
        // 2.3c-2d (D2b-ii, doc 17): a dispatcher native entry that
        // fused forward through an armed slot returns a MULTI-ENTRY
        // per-transition ledger (`ledger_len > 1`) describing the
        // whole fused span. Drain it through the authoritative
        // `replayLedger` graph-walk (origin `.dispatcher_root`) —
        // the same drain the in-burst continuation call uses —
        // instead of the bespoke scalar M1 recognizer this
        // replaces. `replayLedger`'s `.deopt` non-last arm
        // reproduces the old `onSideExit(ct, skip_local)` +
        // sub-case (a)/(b) steering byte-for-byte.
        //
        // 2c-E: gated on bare `ledger_len > 1` — a fused span that
        // TERMINATED in `.prologue_fail` must also drain (the
        // scalar code below only knows the final body: it would
        // read `local_done == 0` off the failing successor, drop
        // the span's committed prefix on the floor, and misroute
        // the zero-exit path). `replayLedger` models both
        // prologue-fail-terminated grammars: `[skip.deopt(M1),
        // ramp.prologue_fail]` (sub-case (c): `onSideExit(skip,
        // local)` + `onSideExit(ramp, 0)` + resume at the skip's
        // anchor — exactly the unarmed native steering) and
        // `[I.loop_done_linked, C.prologue_fail]` (the committed
        // loop-done accounts, the fail breaks the burst at the
        // post-loop PC).
        //
        // Doc 22 §B.2 (B-iv): fused SEED-DECLINE terminals drain
        // here too — the direct handlers above are gated to
        // `ledger_len <= 1`, so a span like `[T.link_terminal,
        // U.seed_hash_decline]` reaches `replayLedger`'s decline
        // arms, which walk the committed prefix and resume
        // deterministic selection at the DECLINER's coherent
        // anchor (no strike, no receipt — a decline is an
        // entry-condition mismatch, not a guard failure). The
        // hash rerun/downgrade happens on re-selection via the
        // direct-entry H1 path, never in-drain.
        if (ran_native and result.ledger_len > 1) {
            // Read before the drain: a burst it runs reuses the scratch.
            const capped = self.trace.ledger_scratch[result.ledger_len - 1].outcome == .yielded;
            const chain = self.trace.driveDispatcherLedger(ct, self.trace.ledger_scratch[0..result.ledger_len], proto, regs, safe_to_arm);
            if (chain.resume_pc) |resume_pc| pc = @intCast(resume_pc);
            // Doc 56 Phase 5: the span ended on an unarmed exit
            // adapter; the slab is coherent at `pc` (its resume pc).
            if (chain.exitSide()) |es| {
                const d = self.consumeExitSideTerminal(mode, es, proto, regs, base, safe_to_arm);
                wctx.dead.retire(&self.trace);
                return d;
            }
            if (self.leaveInlinedFrames(mode, .native_only, chain, pc, proto, regs, base, safe_to_arm)) |d| {
                wctx.dead.retire(&self.trace);
                return d;
            }
            // Doc 89 Phase 4b: the span ended in a committed root's exit,
            // mid-iteration at its record's pc. Exactly the direct
            // committed arm's steering: no anchor-keyed arming.
            if (result.exit_reason == .committed) {
                return self.resumeAfterCommittedSpan(mode, wctx, result, chain, proto, regs, base, safe_to_arm, @intCast(pc));
            }
            // Side-trace precision: if this burst's terminal
            // crossed the hotguard threshold, arm the recording
            // AT the resume so it captures the failing
            // iteration's re-run — the back-edge consumption is
            // one iteration late and records the wrong shape on
            // alternating loops (see the fn doc). Armed via the
            // replay-side pending anchor, which the `.full`
            // prologue consumes at the anchor pc — so a `.fast`
            // dispatch must switch up, exactly as the
            // `wants_prime_side` consumption below does.
            const armed_side = self.trace.consumeSideTraceWantAtResume(proto, @intCast(pc));
            const armed_cont = !armed_side and self.maybeArmContinuationAfterDispatcherBurst(result, proto, @intCast(pc));
            const armed_glue = !armed_side and !armed_cont and self.maybeArmGlueAfterDispatcherBurst(result, proto, safe_to_arm);
            wctx.dead.retire(&self.trace);
            if ((armed_side or armed_cont or armed_glue) and mode == .fast) {
                return .{ .switch_mode_at = pc }; // → .full
            }
            const made_progress = result.completed > 0 or chain.completed > 0;
            if (capped and made_progress and !armed_side and !armed_cont and !armed_glue and safe_to_arm) {
                if (self.loopToReenter(proto, @intCast(pc))) |e| return .{ .enter_loop_at = e };
            }
            return .{ .resume_tier0 = pc };
        }

        // --- hot-exit counting (step 4) ---
        // Pall's `trace_hotside` (lj_trace.c:798): EVERY
        // taken side exit — productive or not — charges
        // its own per-(trace, exit) counter; crossing
        // `hotexit` wants a side trace for the alternate
        // path.
        //
        // A numeric-`for` loop-done exit is a productive completion owned
        // by the continuation machinery (`maybeArmContinuation` below), so
        // it is not counted (`linked_one_trip` exits are loop-done by
        // construction and fall out of the same check).
        //
        // Doc 58 B2 review, blocker 2: a `while`/`repeat` loop's OWN test
        // (`isOwnLoopTest`) IS counted. Its post-loop continuation has no
        // `maybeArmContinuation` leg any more — doc 56's exit-side route
        // is what records it, and that route is fed only from here.
        // `noteTakenExit` routes it to exit-side first and stops it
        // before every legacy route (§4.3, review r3 finding 1: a legacy
        // want would unpatch the entry and record a pass that can only
        // end in LLEAVE). Excluding it here starved exit-side completely.
        //
        // Classify ONCE — this is the per-completion hot path (2M+
        // entries/run on scimark-lu) and each classifier walks trace instrs
        // + proto code.
        const exit_ok = result.exit_instr != std.math.maxInt(u32) and
            result.exit_instr < final.code.instrs.len;
        const numeric_for_done = exit_ok and
            trace.isLoopDoneGuardIndex(final, result.exit_instr);
        const any_loop_done = exit_ok and
            (numeric_for_done or trace.isOwnLoopTestIndex(final, result.exit_instr));
        const count_exit = exit_ok and !numeric_for_done;
        if (std.debug.runtime_safety and exit_ok and !linked_one_trip)
            self.trace.notePeeledFirstSteadyExit(final, result.exit_instr, local_done);
        if (count_exit) {
            // Doc 56 Phases 3–4: a direct run may take the exit-side
            // route — tier-1a always (its executor honours the exit-side
            // state), native when its page carries exit adapters and the
            // exit is the entered trace's own.
            const route: trace.TraceState.ExitRoute = if (!ran_native)
                .tier1a_direct
            else if (self.trace.exitSideNative() and final == ct)
                .native_direct
            else
                .legacy;
            self.trace.noteTakenExit(final, result.exit_instr, local_done, route);
        }

        if (local_done > 0 or linked_one_trip) {
            // This trace did useful work — keep its result.
            // (`linked_one_trip`: the committed loop-done IS one
            // enclosing iteration, replayLedger's `max(local, 1)`.)
            self.trace.onSideExitReceipt(
                final,
                if (linked_one_trip) 1 else local_done,
                result.exit_instr,
                if (linked_one_trip or any_loop_done) 1 else local_done,
                .deferred,
                .entered,
            );
            // Nested-loop linking (Phase 1): if this is an
            // inner numeric-`for` running to completion (its
            // terminal loop guard failed) and the exit lands
            // on an enclosing loop, arm a continuation
            // recording at the post-loop pc. Records the
            // outer body forward; Phase 2 links it back here.
            // Output-neutral (the recording aborts at the
            // inner `for_prep` until Phase 2).
            const native_flushed_to_post = ran_native and ran_native_link_mode and
                final.code.nativeLinkedLoopDone(result.exit_instr);
            self.trace.maybeArmContinuation(final, result.exit_instr, proto);
            // Doc 87 Phase 2: when `native_flushed_to_post` already committed
            // the final iteration to `post_pc`, arming a sibling glue must
            // resume at `post_pc` (handled in `tryRunGlueNative` below), never
            // at the loop header `pc`.
            if (self.trace.pending_exit_anchor == null and !native_flushed_to_post) {
                // Doc 89 §6.15 link contract part 3: unflushed, so the
                // callee's slots still hold the header's values.
                self.maybeArmGlueHere(final, result.exit_instr, proto, .untyped);
            }
            // Coherent-state chaining (doc 16, Phase 2): the
            // prime-side arm counter now lives in the unified
            // hotexit charge above (`noteTakenExit` routes
            // source-branch guard exits to `wants_prime_side`
            // at the `hotexit` threshold), so no separate
            // `countProductiveBranchExit` charge remains — one
            // counter per exit, Pall's `snap->count`.
            // Retire any dead-marked traces before leaving the
            // walk so a stale narrow-lane trace doesn't linger
            // in a slot just because a later trace succeeded.
            // Safe: `continue :outer` abandons the walk, so the
            // freed `*Trace`s are never revisited.
            wctx.dead.retire(&self.trace);
            // Nested-loop linking (Phase 1): a continuation
            // recording just armed (pending at the post-loop
            // pc). Its dispatch-prologue activation hook is
            // `.full`-only, so the inner loop's final-iteration
            // deopt-replay — which walks tier-0 from the inner
            // anchor up to that post-loop pc — must run in
            // `.full`. In `.fast` (the steady state of a hot
            // inner loop) switch up; in `.full` just stay.
            if (!native_flushed_to_post and self.trace.pending_exit_anchor != null) {
                if (mode == .fast) {
                    return .{ .switch_mode_at = pc }; // → .full
                }
                return .{ .resume_tier0 = pc }; // already `.full`
            }
            // Coherent-state chaining (doc 16, Phase 2): the
            // productive branch-guard exit just crossed the arm
            // threshold (`wants_prime_side` set for THIS anchor).
            // Record the current prime iteration as a `.side`
            // trace anchored at this outer header — regs are
            // already coherent here, so tier-0 re-enters at the
            // anchor with no deopt-replay and records
            // `guard_true(p[i]) → inner for_prep → link`. Force
            // `.full` so the replay-side prologue hook fires; do
            // NOT advance pc (regs coherent at `ct.code.anchor`).
            // Self-limiting: `countTracesAt >= 2` (in
            // `noteTakenExit`'s branch route) stops re-arming
            // once the prime side-trace exists, and the commit
            // DONE-latches the parent exit.
            if (self.trace.wants_prime_side) |want| {
                if (!native_flushed_to_post and want.proto == final.code.anchor.proto and want.pc == final.code.anchor.pc and
                    !self.trace.isRecording() and
                    self.trace.pending_replay_anchor == null and
                    !self.trace.isGated(final.code.anchor))
                {
                    self.trace.setPendingReplayAnchor(final.code.anchor);
                    // Hotexit provenance rides into the replay
                    // recording for the commit's DONE latch.
                    self.trace.pending_replay_src = self.trace.prime_want_src;
                    self.trace.prime_want_src = null;
                    self.trace.wants_prime_side = null;
                    self.trace.prime_side_arms +|= 1;
                    wctx.dead.retire(&self.trace);
                    if (mode == .fast) {
                        return .{ .switch_mode_at = pc }; // → .full
                    }
                    return .{ .resume_tier0 = pc }; // already `.full`
                }
            }
            // Nested-loop linking (Phase 3): once the
            // continuation trace exists, a productive
            // inner loop-done exit can chain to it. The
            // chainer commits the final inner iteration
            // from `buf`, runs continuation ⇄ inner-root
            // for a bounded burst, and tells us where
            // tier-0 should resume when it yields.
            // Doc 58: only a numeric `for` loop-done chains here. A
            // `while`/`repeat` condition guard is an ordinary exit — its
            // continuation at the post-loop pc is reached through the
            // exit-side route, not through a loop-done materialization.
            if (ran_native and ran_native_link_mode) {
                if (self.trace.driveChain(final, result, proto, trace_regs, .native_only, .native_numeric_for_done, &.{}, safe_to_arm, self.unicode_version_pinned)) |chain| {
                    if (chain.resume_pc) |resume_pc| pc = @intCast(resume_pc);
                    const served = self.resumeChainEnd(mode, .native_only, chain, pc, proto, trace_regs, base, safe_to_arm);
                    wctx.dead.retire(&self.trace);
                    return served orelse .{ .resume_tier0 = pc };
                }
                if (self.tryRunGlueNative(mode, final, result, proto, regs, safe_to_arm)) |d| {
                    wctx.dead.retire(&self.trace);
                    return d;
                }
                // The page committed the final trip to the post-loop pc
                // (`native_flushed_to_post`) and nothing ran there: the
                // chain can skip the continuation that put the page in link
                // mode (an allocating one under the observation blackout, a
                // precise one). Tier 0 resumes at that pc; the loop header
                // would run the finished loop's body again.
                if (native_flushed_to_post) {
                    const post_pc: usize = trace.guardExitPc(final.code.instrs[result.exit_instr]) orelse
                        @panic("linked loop-done without a post-loop pc");
                    wctx.dead.retire(&self.trace);
                    if (self.trace.pending_exit_anchor != null) {
                        if (mode == .fast) return .{ .switch_mode_at = post_pc };
                        return .{ .resume_tier0 = post_pc };
                    }
                    if (mode == .full and self.runFastPath()) return .{ .switch_mode_at = post_pc };
                    return .{ .resume_tier0 = post_pc };
                }
            } else if (!ran_native) {
                if (self.trace.driveChain(final, result, proto, trace_regs, .ir, .{ .ir_numeric_for_done = buf }, &.{}, safe_to_arm, self.unicode_version_pinned)) |chain| {
                    if (chain.resume_pc) |resume_pc| pc = @intCast(resume_pc);
                    const served = self.resumeChainEnd(mode, .ir, chain, pc, proto, trace_regs, base, safe_to_arm);
                    wctx.dead.retire(&self.trace);
                    return served orelse self.finishChainGlueExit(mode, .ir, chain, proto, safe_to_arm, pc);
                }
                if (self.tryRunGlueTier1a(mode, final, result, proto, trace_regs, buf, safe_to_arm)) |d| {
                    wctx.dead.retire(&self.trace);
                    return d;
                }
            }
            // Coherent-state chaining (doc 16, Phase 2): a
            // productive *source-level branch-guard* exit
            // (nsieve's `guard_false(p[i])` firing on a prime
            // after committing composite iterations) leaves regs
            // coherent at the outer header — the same loop-header
            // re-entry deopt discipline as the zero-exit path
            // below. Chain to a same-anchor sibling the cold walk
            // didn't run — the prime side-trace armed by 2D — so
            // the prime iteration + following composites run in
            // the linked burst instead of dropping to tier-0.
            // Seed `initially_excluded` with the walk's `visited`
            // set (don't re-run the skip trace or a sibling
            // already tried this back-edge). Native tier when the
            // failed trace ran native (chain native→native),
            // tier-1a otherwise. Null (no prime side-trace yet, or
            // its inner guards failed) falls through to the T3
            // handoff → tier-0 at the header, unchanged: the skip
            // trace already committed its composites, so `i` has
            // advanced and tier-0 runs the prime iteration and
            // makes progress (no spin).
            //
            // `regs` (the live tier-0 register file) is
            // passed, not a trace-local `trace_regs`, and
            // that is intentional. NOT because the entered
            // traces are input-free — since B-iii/B-iv
            // (doc 22 §B.3/§B.5) `findLinkTrace` admits
            // SEEDED continuations, so `t.code.inputs.len` is
            // routinely nonzero. The reason is that a
            // trace's `inputs` are non-register state
            // (upvalues, globals, hash cells) resolved
            // through the seed path into its own slab —
            // never a remapping OF registers. Loop/link
            // roots still read their register state
            // directly from the coherent file at their
            // anchor, so there is nothing to thread and
            // the live regs remain exactly what each
            // entered trace expects.
            // Doc 58 §4.3: a loop's own test has the SHAPE of a source-branch
            // guard (`guard_true` from a `jmp_if_false`) but it is a
            // COMPLETION — chaining to a same-anchor sibling could only
            // re-check a finished loop. `isSourceBranchGuardExit` excludes
            // it, so no test is needed here.
            if (self.trace.isSourceBranchGuardExit(final, result.exit_instr)) {
                const excl = ChainExclusion.of(final, ct, wctx.visited);
                if (ran_native) {
                    if (self.trace.driveChain(final, result, proto, regs, .native_only, .ordinary_header, excl.slice(), safe_to_arm, self.unicode_version_pinned)) |chain| {
                        if (chain.resume_pc) |resume_pc| pc = @intCast(resume_pc);
                        const served = self.resumeChainEnd(mode, .native_only, chain, pc, proto, regs, base, safe_to_arm);
                        wctx.dead.retire(&self.trace);
                        return served orelse .{ .resume_tier0 = pc };
                    }
                } else {
                    if (self.trace.driveChain(final, result, proto, regs, .ir, .ordinary_header, excl.slice(), safe_to_arm, self.unicode_version_pinned)) |chain| {
                        if (chain.resume_pc) |resume_pc| pc = @intCast(resume_pc);
                        const served = self.resumeChainEnd(mode, .ir, chain, pc, proto, regs, base, safe_to_arm);
                        wctx.dead.retire(&self.trace);
                        return served orelse self.finishChainGlueExit(mode, .ir, chain, proto, safe_to_arm, pc);
                    }
                }
            }
            // T3 drop-to-fast on the productive-trace path.
            // The handoff at the bottom of the back-edge
            // block is bypassed by this `continue :outer`,
            // so without this a loop that just finished
            // recording and now enters its native trace
            // every iteration would stay in `.full` forever
            // (correct, but it keeps the elided prologue
            // hooks on the tier-0 deopt iterations). Once
            // recording is done and no other hook is live,
            // park `pc` and re-enter `.fast`. Taken once at
            // the transition; in `.fast` this is compiled
            // out, so steady-state native entry is unbranched.
            if (mode == .full and self.runFastPath()) {
                return .{ .switch_mode_at = pc };
            }
            return .{ .resume_tier0 = pc };
        }
        // Zero iterations: apply the penalty, then try
        // the next trace at this anchor.
        self.trace.onSideExitReceipt(
            final,
            0,
            result.exit_instr,
            0,
            .deferred,
            if (result.exit_reason == .prologue_fail) .entry_refusal else .entered,
        );

        // Widen-eviction: if this trace's array lane guard
        // can never pass again (the live array widened past
        // it, monotonically), mark it for retirement so its
        // anchor slot frees for the stabilised wider-lane
        // trace. Deferred to after the walk (see `dead`).
        //
        // 2.3c-0d (doc 17): eviction retires the trace we ENTERED at
        // this anchor (`ct`). `dead ⊆ visited` (both capped at 8), and
        // a fused child (`final != ct`) is not a member of this
        // anchor's walk — it lives at its own anchor and widen-evicts
        // itself there (P-E then resets `ct`'s arm). So eviction stays
        // a `ct`-slot question even though the failing lane-guard shape
        // is a `final` fact; gate on `final == ct` to keep a fused
        // child out of this anchor's `dead` list. Byte-identical now
        // (`final == ct` always).
        if (final == ct and !wctx.dead.full() and self.trace.laneWidenedPast(ct, regs)) {
            wctx.dead.add(ct);
        }

        // --- coherent-anchor chaining (doc 16) ---
        // After this zero-exit the registers are coherent at
        // `ct.code.anchor`, so chain to a same-anchor sibling the
        // cold walk hasn't run (e.g. an outer-header prime
        // side-trace). Seed `initially_excluded` with the
        // walk's `visited` set so we neither re-run the trace
        // that just failed nor re-penalize a sibling already
        // tried this back-edge.
        //
        // Tier selection mirrors the productive branch-guard
        // site above: chain native→native when the failed
        // trace ran native (`ran_native`, set at trace entry),
        // tier-1a otherwise. Previously this site hardcoded
        // `.ir` even under `--jit-native`, so a native
        // zero-exit that chained a same-anchor sibling dropped
        // that sibling to tier-1a — the coherent regs are
        // identical, so it was inert at the default
        // `min_useful`, but latent once chaining fires. Keying
        // off `ran_native` (a mode-invariant fact — the trace
        // either has native code or it doesn't) preserves C5.
        // `tier` is a comptime param, so branch on `ran_native`
        // into two literal-tier calls (as the branch-guard site
        // above does) rather than a runtime tier value.
        const excl = ChainExclusion.of(final, ct, wctx.visited);
        if (ran_native) {
            if (self.trace.driveChain(final, result, proto, regs, .native_only, .ordinary_header, excl.slice(), safe_to_arm, self.unicode_version_pinned)) |chain| {
                if (chain.resume_pc) |resume_pc| pc = @intCast(resume_pc);
                const served = self.resumeChainEnd(mode, .native_only, chain, pc, proto, regs, base, safe_to_arm);
                wctx.dead.retire(&self.trace);
                return served orelse .{ .resume_tier0 = pc };
            }
        } else {
            if (self.trace.driveChain(final, result, proto, regs, .ir, .ordinary_header, excl.slice(), safe_to_arm, self.unicode_version_pinned)) |chain| {
                if (chain.resume_pc) |resume_pc| pc = @intCast(resume_pc);
                const served = self.resumeChainEnd(mode, .ir, chain, pc, proto, regs, base, safe_to_arm);
                wctx.dead.retire(&self.trace);
                return served orelse self.finishChainGlueExit(mode, .ir, chain, proto, safe_to_arm, pc);
            }
        }
        return .{ .next_candidate = .unusable };
    }

    /// Doc 20 Phase 3: common patched-entry tail for `.jfor_loop` and
    /// `.jloop`. The opcode arms own their exact canonical step semantics;
    /// once a back-edge is taken they both enter through the one Phase-0a
    /// `enterSelectedTrace` routine and share strike/unpatch accounting.
    inline fn enterPatchedTrace(
        self: *Vm,
        comptime mode: ExecMode,
        patch: *trace.EntryPatch,
        slot: u16,
        closure: *const function.Closure,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        pc: usize,
        /// Doc 84 §4.2: `oneShotGate` already asked the quiet predicate
        /// about the incumbent's compiled page and it refused. Nothing
        /// between the gate and the incumbent's entry below changes an
        /// input of the predicate, so the walk does not ask again.
        quiet_refused: bool,
    ) EntryDirective {
        const ct = patch.trace; // live pre-drain ⇒ valid (§R7-2)
        // Doc 44 D12b (round 6 change 4): one-shot is a BEHAVIOR class (head
        // + cont share the walk/retention/want/evidence machinery), but every
        // per-anchor operation below is keyed on the EXACT anchor pc — a
        // proto now has many one-shot anchors, and a cont-anchor-A row must
        // never validate (or select siblings) against cont-anchor-B.
        const anchor_pc = ct.code.anchor.pc;
        const is_head = trace.anchorKind(anchor_pc) == .head;
        const one_shot = trace.isOneShotAnchor(anchor_pc);
        var dead: WalkDead = .{};
        // The walk marks each candidate visited before entering. Seed the
        // exclusion set with the incumbent; the head sibling walk
        // (`finishPatchedWalk`) grows it.
        var visited: [trial_visited_cap]*trace.Trace = undefined;
        visited[0] = ct;
        var wctx: TrialWalkCtx = .{
            .visited = visited[0..1],
            .dead = &dead,
        };
        // Doc 44 D10: fresh evidence channel per walk — a failer recorded by
        // a PREVIOUS activation's walk must never pair with this walk's
        // completion (the "different trace completed the SAME call" claim
        // only holds within one walk). Same freshness rule for the burst
        // visited scratch: stale ids from a prior activation's burst must
        // not shrink THIS walk's candidate set.
        if (one_shot) {
            self.trace.head_walk_fail = null;
            self.trace.head_burst_visited_len = 0;
        }
        if (is_head) {
            // Doc 44 D12a (A2): consume the descent-bottom failer carry. The
            // `call_seq` pin proves this walk belongs to the very activation
            // the descent deopted in (globally monotone — a stale carry can
            // never false-match); a mismatch means that activation died, so
            // discard. On match the carry seeds `head_walk_fail` AFTER the
            // freshness reset above — this walk's completion then pairs with
            // the descender's bottom exit (`noteSiblingTerminal`), which is
            // what arms descender@exit → base-case sibling and lets the
            // descent finish natively next time (the fib(27)-shape fix).
            if (self.trace.pending_descent_fail) |pdf| {
                self.trace.pending_descent_fail = null;
                if (pdf.call_seq == self.frames[self.depth - 1].call_seq)
                    self.trace.head_walk_fail = pdf.exit;
            }
        }
        // A1' (doc 45 / task 27, codex 01a08f8d): ordinary-probe consumer.
        // BEFORE the native-decline check and before attempting the (possibly
        // precise) incumbent — so the probe fires at the same deterministic
        // entry in native AND tier-1a modes and the population stays
        // mode-independent. The steady-state cost is one branch
        // (`ordinary_probe_count == 0`). Transfer rules mirror the head-want
        // transfer below: never while a recording or another pending is in
        // flight; a gate-barred or population-full anchor resolves the probe
        // as hopeless instead (which re-opens the D6.1 decline memo).
        if (one_shot and self.trace.ordinaryProbeNeeded(.{ .proto = proto, .pc = anchor_pc, .proto_id = proto.id })) {
            const akey = trace.AnchorKey{ .proto = proto, .pc = anchor_pc, .proto_id = proto.id };
            if (self.trace.recordingAbandoned(akey) or
                self.trace.countTracesAt(akey) >= self.trace.config.max_traces_per_anchor)
            {
                // PERMANENT resolution only — a transient strike cooldown
                // skips the transfer below (recordingBarred) but keeps the
                // probe alive for a retry once the window elapses.
                self.trace.clearOrdinaryProbe(akey);
            } else if (!self.trace.isRecording() and !self.trace.recordingBarred(akey) and
                self.trace.pending_call_anchor == null and
                self.trace.pending_ret_anchor == null)
            {
                // The flag is NOT cleared here: it survives an aborted probe
                // (retries bounded by the record gate) and resolves only on
                // ordinary commit / barred / full. Nothing below ran yet — no
                // dead traces, no patch mutation — so returning directly is
                // safe (§R6-1 order untouched).
                self.trace.dbg("ordinary-probe transfer: arming forced-ordinary recording at anchor pc={d}", .{anchor_pc});
                if (is_head) {
                    self.trace.setPendingCallAnchor(.{
                        .proto = proto,
                        .base = base,
                        .call_seq = self.frames[self.depth - 1].call_seq,
                        .force_ordinary = true,
                    });
                } else {
                    self.trace.setPendingRetAnchor(.{
                        .proto = proto,
                        .resume_pc = trace.entryPc(anchor_pc),
                        .base = base,
                        .call_seq = self.frames[self.depth - 1].call_seq,
                        .force_ordinary = true,
                    });
                }
                return .{ .switch_mode_at = pc };
            }
        }
        // Doc 45 D6.1 (native safety net, one-shot flavor — codex-reviewed):
        // under `--jit-native`, a one-shot candidate that cannot run natively
        // (`nativeFor == null`, e.g. a precise trace — the native acceptance
        // checklist is loop-anchor-only) is NEVER entered on tier-1a: per-call
        // one-shot entries have no iteration amortization, so tier-1a entry +
        // receipt + (for precise) snapshot materialization is a strict loss vs
        // the tier-0 body (binary-trees: 1.32M such entries cost +40% wall).
        // A declined candidate is indistinguishable from an unselected one —
        // no receipts, no accounting. Loop-anchor patched entries are
        // untouched: a loop patch exists only for a compiled page, or for
        // a stitched root that has one under native or is precise
        // (`installPending`). (A budget-bailed precise LOOP trace amortizes
        // tier-1a over its iterations and has nowhere else to run — codex
        // point 9; it is entered by the anchor walk.)
        const native_mode = self.trace.config.native_codegen;
        // Memo eligibility: stays true only while EVERY visited candidate was
        // a native-unsupported decline (any real entry or steering kills it).
        var all_nonnative_declines = one_shot and native_mode;
        // Doc 44 D9: quiet-first for one-shot anchors (head + cont, D12b) —
        // the lean episode when nothing that could observe or steer it is
        // live; the full path otherwise. (`enterHeadNativeQuiet` is
        // anchor-exact throughout: every receipt/evidence call keys on
        // `ct.code.anchor`, and cont pages never emit the push epilogue.)
        var directive: EntryDirective = undefined;
        if (one_shot and native_mode and self.trace.nativeFor(ct) == null) {
            self.trace.dbg("one-shot native-unsupported decline: trace={d}", .{ct.id});
            directive = .{ .next_candidate = .unusable };
        } else if (one_shot) {
            all_nonnative_declines = false;
            if (std.debug.runtime_safety and quiet_refused) std.debug.assert(self.headEpisodeQuiet(ct) == null);
            const quiet = if (quiet_refused) null else self.headEpisodeQuiet(ct);
            directive = if (quiet) |nt|
                self.enterHeadNativeQuiet(ct, nt, closure, proto, regs, base)
            else
                self.enterSelectedTrace(mode, ct, closure, proto, regs, base, pc, &wctx);
        } else if (ct.code.endsInTerminal()) {
            // Trace stitching (doc 44): a loop root that ends at a host call
            // is a one-shot episode like a head: the lean entry when nothing
            // could observe it. Its sibling walk stays the loop grammar's.
            directive = if (self.headEpisodeQuiet(ct)) |nt|
                self.enterHeadNativeQuiet(ct, nt, closure, proto, regs, base)
            else
                self.enterSelectedTrace(mode, ct, closure, proto, regs, base, pc, &wctx);
        } else {
            directive = self.enterSelectedTrace(mode, ct, closure, proto, regs, base, pc, &wctx);
        }
        return self.finishPatchedWalk(mode, patch, slot, closure, proto, regs, base, pc, anchor_pc, native_mode, &visited, &wctx, directive, all_nonnative_declines);
    }

    /// Everything `enterPatchedTrace` does after the incumbent's entry: the
    /// one-shot sibling walk, the want transfer, the decline memo, the
    /// strike accounting and the safe-point drain. `visited[0]` is the
    /// incumbent, `wctx` the walk context its entry used (or would have)
    /// and `first` its directive. Split out so the one-shot lane
    /// (`enterOneShotLane`, doc 84 §4.2) can fall into it after an entry
    /// that skipped the prelude; inline, so `enterPatchedTrace` is the same
    /// code as before the split.
    inline fn finishPatchedWalk(
        self: *Vm,
        comptime mode: ExecMode,
        patch: *trace.EntryPatch,
        slot: u16,
        closure: *const function.Closure,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        pc: usize,
        anchor_pc: u32,
        native_mode: bool,
        visited: *[trial_visited_cap]*trace.Trace,
        wctx: *TrialWalkCtx,
        first: EntryDirective,
        first_all_nonnative_declines: bool,
    ) EntryDirective {
        const is_head = trace.anchorKind(anchor_pc) == .head;
        const one_shot = trace.isOneShotAnchor(anchor_pc);
        var directive = first;
        var all_nonnative_declines = first_all_nonnative_declines;
        var nvisited: usize = 1;
        // Doc 44 D10: a fused burst entered several owners — exclude them
        // from re-selection this walk.
        if (one_shot) {
            self.mergeHeadBurstVisited(visited[0..], &nvisited);
            wctx.visited = visited[0..nvisited];
        }
        // Doc 44 D8 (P1a): the one-shot sibling walk. On a zero exit from the
        // incumbent, try the EXACT anchor's other traces —
        // `nextTraceExcluding` is the same deterministic selection the loop
        // walk uses (highest hit_count, registry insertion order as
        // tiebreak). Each candidate's entry is coherent (a one-shot guard
        // fail leaves regs untouched at the entry pc). Removal stays safe
        // mid-walk: `removeTrace` is cache-scan-guarded (idempotent), and
        // every candidate is selected from the LIVE cache immediately before
        // entry.
        var walk_truncated = false;
        if (one_shot) {
            while (directive == .next_candidate) {
                if (nvisited >= trial_visited_cap) {
                    // Capacity: unvisited siblings may remain — all-declined
                    // strike semantics require all-visited (review round 2).
                    walk_truncated = self.trace.nextTraceExcluding(proto, anchor_pc, visited[0..nvisited]) != null;
                    break;
                }
                const sib = self.trace.nextTraceExcluding(proto, anchor_pc, visited[0..nvisited]) orelse break;
                visited[nvisited] = sib;
                nvisited += 1;
                wctx.visited = visited[0..nvisited];
                // D6.1: same native safety net per sibling — a compiled
                // sibling after an unsupported incumbent still gets tried
                // (the decline leaves `.next_candidate`, so the walk moves
                // on rather than refusing the whole anchor).
                if (native_mode and self.trace.nativeFor(sib) == null) {
                    self.trace.dbg("one-shot native-unsupported decline: trace={d}", .{sib.id});
                    continue;
                }
                all_nonnative_declines = false;
                // D9: each sibling retries the quiet path — a prior zero
                // exit's penalty insert correctly forces the full path.
                directive = if (self.headEpisodeQuiet(sib)) |nt|
                    self.enterHeadNativeQuiet(sib, nt, closure, proto, regs, base)
                else
                    self.enterSelectedTrace(mode, sib, closure, proto, regs, base, pc, wctx);
                // Doc 44 D10: merge this entry's fused-burst owners too.
                self.mergeHeadBurstVisited(visited[0..], &nvisited);
                wctx.visited = visited[0..nvisited];
            }
            // Doc 44 D8: every candidate declined this activation — consume a
            // standing sibling want on the CURRENT activation (review round
            // 2's reframe): transfer it into the kind-matching pending
            // (`pending_call_anchor` for a head, `pending_ret_anchor` for a
            // cont — D12b) pinned to this frame's `call_seq` and park through
            // the `.full` prologue, so the matching consumer arms at the
            // entry pc of the very activation whose path just failed every
            // candidate. EXACT-key match (round 6 change 4). Transfer rules:
            // never while a recording is active or another pending exists;
            // re-check the gate.
            if (directive == .next_candidate) {
                if (self.trace.wants_head_sibling) |wanted| {
                    if (wanted.proto == proto and wanted.pc == anchor_pc and
                        !self.trace.isRecording() and self.trace.pending_call_anchor == null and
                        self.trace.pending_ret_anchor == null and
                        !self.trace.isRecordGated(wanted))
                    {
                        self.trace.wants_head_sibling = null;
                        const src = self.trace.head_want_src;
                        self.trace.head_want_src = null;
                        self.trace.dbg("head-want transfer: arming sibling recording on current activation (src t={?})", .{if (src) |s| s.trace_id else null});
                        if (is_head) {
                            self.trace.setPendingCallAnchor(.{
                                .proto = proto,
                                .base = base,
                                .call_seq = self.frames[self.depth - 1].call_seq,
                            });
                        } else {
                            self.trace.setPendingRetAnchor(.{
                                .proto = proto,
                                .resume_pc = trace.entryPc(anchor_pc),
                                .base = base,
                                .call_seq = self.frames[self.depth - 1].call_seq,
                            });
                        }
                        directive = .{ .switch_mode_at = pc };
                    }
                }
            }
        }
        // A patched entry has no back-edge sibling walk. If a zero-progress
        // exit made a LOOP side want hot, consume it at the coherent header
        // now; otherwise the back-edge arm is one iteration late and records
        // the old shape again. (Loop anchors only — one-shot wants are
        // consumed above.)
        if (!one_shot and directive == .next_candidate and self.trace.consumeSideTraceWantAtResume(proto, @intCast(pc))) {
            directive = if (mode == .fast)
                .{ .switch_mode_at = pc }
            else
                .{ .resume_tier0 = pc };
        }
        // §R6-1/§R7-1 strict order: inspect the stable slot before the drain,
        // mark strike exhaustion, retire dead traces, drain the entire pending
        // set, then never touch `patch` again (the slot may have been reused).
        // D6.1 memo: a FULL walk that declined every candidate as
        // native-unsupported (nothing entered, nothing steered, not
        // truncated) short-circuits future `opJFuncHead`/`opJCont` entries to
        // the canonical tier-0 instruction until the next cache mutation
        // (`cache_gen` bump — a later native-capable sibling reopens the
        // walk). The patch itself stays installed: unpatching would churn
        // through `maybeRepatchHead`/`maybeRepatchCont`, which reinstall
        // without a native-support check.
        // A1' guard: while an ordinary probe is outstanding at this anchor
        // (transfer conditions above didn't hold this entry — e.g. a recording
        // was in flight), the memo must NOT arm: the fast path would bypass
        // this walk and the probe could never fire again. The probe resolves
        // (commit / barred / full) in bounded time, re-opening the memo.
        if (patch.live and all_nonnative_declines and !walk_truncated and
            directive == .next_candidate and
            !self.trace.ordinaryProbeNeeded(.{ .proto = proto, .pc = anchor_pc, .proto_id = proto.id }))
        {
            patch.native_decline_gen = self.trace.registry.cache_gen;
            self.trace.dbg("one-shot native-decline memo: anchor pc={d} gen={d}", .{ anchor_pc, patch.native_decline_gen });
        }
        if (patch.live) {
            if (directive == .next_candidate) {
                // Doc 44 D8 (review round 2 blocker 1): a one-shot patch
                // accrues NO retirement strikes while the EXACT anchor is
                // below sibling capacity or the walk truncated —
                // `patch_strikes (4) < hotexit (10)` would retire the SOLE
                // entry before any exit could ever get hot, reproducing the
                // P0 coverage collapse. At capacity, with every sibling
                // visited, ordinary strikes resume.
                const head_retention = one_shot and (walk_truncated or
                    self.trace.countTracesAt(.{ .proto = proto, .pc = anchor_pc, .proto_id = proto.id }) < self.trace.config.max_traces_per_anchor);
                if (!head_retention) {
                    patch.strikes +|= 1;
                    if (patch.strikes >= self.trace.config.patch_strikes)
                        self.trace.markEntryPatchPending(slot);
                }
            } else {
                patch.strikes = 0;
            }
        }
        wctx.dead.retire(&self.trace);
        self.trace.drainEntryPatchWork();
        return directive;
    }

    /// Doc 84 §4.2: where a `jfunc_head`/`jcont` entry goes (`oneShotGate`).
    const OneShotRoute = union(enum) {
        /// The one-shot lane, on this compiled page.
        lane: *const nativegen.CompiledTrace,
        /// `enterPatchedTrace`. True when the quiet predicate already
        /// refused the incumbent's compiled page.
        walk: bool,
        /// The canonical instruction, on tier 0.
        canonical,
        /// The deferred unpatch (§R6-1), then the canonical instruction.
        unpatch,
    };

    /// Doc 84 §4.2: the one gate of a one-shot patch site, tested by
    /// `opJFuncHead` and `opJCont` before anything else.
    ///
    /// The settled case is three loads. `fast_block == 0` is the suspension
    /// test and the bypass set in one word (recording, the pending anchors,
    /// `suspend_ctl`, safepoint lines), plus the quiet predicate's two
    /// frame-link arms. Its `vm_final_cut` bit is no dispatch condition;
    /// refusing on it is only conservative. With the patch live and no exec
    /// log as well, every long-form test below is known to pass, and the
    /// entry is the lane or the walk:
    /// - The lane, when the walk prelude has nothing to consume (no descent
    ///   carry, no ordinary probe) and the quiet predicate admits the
    ///   patch's trace. The decline memo needs no test: it is armed only
    ///   after a walk found the patch's trace native-unsupported, which is
    ///   permanent, and the quiet predicate requires a compiled page.
    /// - The walk otherwise. When the predicate refused a compiled page the
    ///   walk is told and does not ask again; the memo cannot stand there
    ///   either. A page that is not compiled yet may be compiled by the
    ///   walk, so that case takes the memo test and asks again.
    ///
    /// Any other state runs the long form, which is the handlers' gate
    /// sequence from before the lane.
    inline fn oneShotGate(
        self: *Vm,
        comptime mode: ExecMode,
        patch: *const trace.EntryPatch,
        comptime site: enum { head, cont },
    ) OneShotRoute {
        const ts = &self.trace;
        if (ts.fast_block == 0 and patch.live and !ts.config.record_exec_log) {
            self.assertOneShotSettled(mode);
            if (ts.pending_descent_fail == null and ts.ordinary_probe_count == 0) {
                const ct = patch.trace;
                if (self.headEpisodeQuiet(ct)) |nt| {
                    self.assertOneShotLaneAdmission(patch);
                    return .{ .lane = nt };
                }
                if (ct.native == .compiled) {
                    if (std.debug.runtime_safety) std.debug.assert(patch.native_decline_gen != ts.registry.cache_gen);
                    return .{ .walk = true };
                }
            }
        } else {
            // Doc 63 §5.9: suspended, run the canonical instruction before
            // the non-live recovery, without touching the patch.
            if (self.jitSuspended(mode)) return .canonical;
            if (!patch.live) return .unpatch;
            // §R1-5 bypass set (the loop arms' set + the pending call
            // anchor): under any live observation/recording hook, present
            // the canonical instruction to the ordinary handler so
            // recording and replay see virgin behaviour. Coverage is NOT in
            // this set (unlike the loop arms): a loop anchor still enters
            // its trace through the back-edge walk under coverage, but the
            // patch is a one-shot anchor's ONLY entry — bypassing here
            // would make `--jit-stats` report 0%% one-shot residency by
            // construction. The terminal consumer attributes the hop.
            if (ts.isRecording() or self.suspend_ctl != null or
                self.record_safepoint_lines or ts.config.record_exec_log or
                ts.pending_exit_anchor != null or
                ts.pending_replay_anchor != null or
                ts.pending_call_anchor != null)
            {
                return .canonical;
            }
            switch (site) {
                // A `.cont` recording arming at this very pc must see the
                // virgin instruction.
                .cont => if (ts.pending_ret_anchor != null) return .canonical,
                // Always null at a head. Every setter flips to `.full` and
                // parks at the anchor's resume pc, whose prologue consumes
                // or discards it (`maybeStartCont`). The one pending that
                // survives a prologue is kept at its host call's pc, which
                // is a `call`; pc 0 never is (the callee is loaded first).
                .head => if (std.debug.runtime_safety) std.debug.assert(ts.pending_ret_anchor == null),
            }
        }
        // Doc 45 D6.1 fast decline: a prior full walk proved every candidate
        // at this anchor is native-unsupported (memo keyed to `cache_gen`;
        // any commit/retirement invalidates it). Run the canonical tier-0
        // instruction — one compare instead of a decline-walk per call. A
        // standing sibling want forces the full walk (its transfer must be
        // consumed there).
        if (ts.config.native_codegen and
            patch.native_decline_gen == ts.registry.cache_gen and
            ts.wants_head_sibling == null)
        {
            return .canonical;
        }
        return .{ .walk = false };
    }

    /// Safe builds: the settled test (`fast_block == 0`, no exec log) proves
    /// the long form's suspension test and bypass set, `jcont`'s pending
    /// return anchor included.
    inline fn assertOneShotSettled(self: *Vm, comptime mode: ExecMode) void {
        if (!std.debug.runtime_safety) return;
        const ts = &self.trace;
        std.debug.assert(ts.fast_block == self.fastBlockReference());
        std.debug.assert(!self.jitSuspended(mode));
        std.debug.assert(!(ts.isRecording() or self.suspend_ctl != null or
            self.record_safepoint_lines or ts.config.record_exec_log or
            ts.pending_exit_anchor != null or ts.pending_replay_anchor != null or
            ts.pending_call_anchor != null or ts.pending_ret_anchor != null));
    }

    /// Safe builds: an entry admitted to the lane passes the tests of the
    /// long form and of `enterPatchedTrace`'s prelude that the gate does
    /// not spell out itself.
    inline fn assertOneShotLaneAdmission(self: *Vm, patch: *const trace.EntryPatch) void {
        if (!std.debug.runtime_safety) return;
        const ts = &self.trace;
        const ct = patch.trace;
        std.debug.assert(patch.native_decline_gen != ts.registry.cache_gen);
        std.debug.assert(trace.isOneShotAnchor(ct.code.anchor.pc));
        std.debug.assert(!ts.ordinaryProbeNeeded(ct.code.anchor));
        std.debug.assert(ct.native == .compiled and ts.config.native_codegen);
    }

    /// Doc 84 §4.2: the one-shot lane. An admitted head or continuation
    /// entry runs the quiet episode directly. The walk prelude reduces to
    /// its two evidence resets, because admission proved the rest has
    /// nothing to consume. The epilogue reduces to the strike reset when
    /// the episode completed and left nothing to merge or drain, and to
    /// nothing when the episode declined and the walk tail has nothing to
    /// do (`laneDeclineSettled`); any other outcome falls into the shared
    /// walk tail with the incumbent visited.
    inline fn enterOneShotLane(
        self: *Vm,
        comptime mode: ExecMode,
        patch: *trace.EntryPatch,
        slot: u16,
        nt: *const nativegen.CompiledTrace,
        closure: *const function.Closure,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        pc: usize,
    ) EntryDirective {
        const ts = &self.trace;
        const ct = patch.trace;
        const anchor_pc = ct.code.anchor.pc;
        // The prelude's freshness resets (doc 44 D10), verbatim.
        ts.head_walk_fail = null;
        ts.head_burst_visited_len = 0;
        if (std.debug.runtime_safety) ts.one_shot_lane_entries +%= 1;
        const directive = self.enterHeadNativeQuiet(ct, nt, closure, proto, regs, base);
        // A completion with no burst owners to merge and no patch work to
        // drain: the epilogue is the strike reset, in its §R6-1 place
        // (the slot is stable, nothing drained yet).
        if (directive != .next_candidate and ts.head_burst_visited_len == 0 and
            ts.registry.entry_registry.entry_patch_dirty == 0)
        {
            if (patch.live) patch.strikes = 0;
            return directive;
        }
        if (directive == .next_candidate and self.laneDeclineSettled(patch, ct, proto, anchor_pc)) {
            self.assertLaneDeclineSettled(ct, proto, anchor_pc);
            if (std.debug.runtime_safety) ts.one_shot_lane_lean_declines +%= 1;
            return directive;
        }
        return self.finishOneShotLane(mode, patch, slot, closure, proto, regs, base, pc, ct, anchor_pc, directive);
    }

    /// Doc 84 §3.6: the lane's incumbent declined (an entry refusal, a seed
    /// decline or a zero exit) and the walk tail would do nothing, so the
    /// canonical instruction runs next. Each line is one step of
    /// `finishPatchedWalk` proven a no-op:
    /// - The incumbent is the only trace at its exact anchor, so the
    ///   sibling walk has no candidate. A declined entry ran no guest
    ///   code, so `ct` and its list links are as they were at entry.
    /// - With one trace the anchor is below sibling capacity (the config
    ///   term), so the patch takes no strike (doc 44 D8).
    /// - No sibling want stands for this anchor (the entry's own receipts
    ///   may have just raised one; the tail transfers it).
    /// - No burst owners to merge and no patch work to drain.
    /// The decline memo is not armed either way: the incumbent was entered.
    ///
    /// The patch tests come first because they are what makes `ct` safe to
    /// read. The entry's lease has been lowered, so a trace retired during
    /// the entry is destroyed by now. Retiring `ct` marks its entry slot
    /// pending, which clears `live`, and only an install sets it again; an
    /// install needs a commit or a repatch, and neither can bind this slot
    /// to a new record at `ct`'s address within one declined entry. The
    /// slot's record itself is never freed while the VM runs.
    ///
    /// `noinline` on measurement: inlined, the lane's completing entries
    /// paid two instructions each for it (call_small_fn +0.14%); as a call
    /// they pay nothing and a decline pays eight.
    noinline fn laneDeclineSettled(self: *Vm, patch: *const trace.EntryPatch, ct: *const trace.Trace, proto: *const Proto, anchor_pc: u32) bool {
        const ts = &self.trace;
        if (!patch.live or patch.trace != ct) return false;
        if (ts.head_burst_visited_len != 0 or ts.registry.entry_registry.entry_patch_dirty != 0) return false;
        if (!ct.anchor_linked or ct.anchor_prev != null or ct.anchor_next != null) return false;
        if (ts.config.max_traces_per_anchor <= 1) return false;
        if (ts.wants_head_sibling) |wanted| {
            if (wanted.proto == proto and wanted.pc == anchor_pc) return false;
        }
        return true;
    }

    /// Safe builds: `laneDeclineSettled` against the walk tail's own tests.
    inline fn assertLaneDeclineSettled(self: *Vm, ct: *trace.Trace, proto: *const Proto, anchor_pc: u32) void {
        if (!std.debug.runtime_safety) return;
        const ts = &self.trace;
        const visited = [_]*trace.Trace{ct};
        std.debug.assert(ts.nextTraceExcluding(proto, anchor_pc, &visited) == null);
        std.debug.assert(ts.countTracesAt(.{ .proto = proto, .pc = anchor_pc, .proto_id = proto.id }) < ts.config.max_traces_per_anchor);
        std.debug.assert(trace.isOneShotAnchor(anchor_pc));
    }

    /// The lane's slow tail: the incumbent zero-exited, or its episode left
    /// burst owners or patch work behind. Runs the shared walk tail from
    /// the state `enterPatchedTrace` would have after the same entry (the
    /// incumbent visited, nothing dead, a real entry made).
    noinline fn finishOneShotLane(
        self: *Vm,
        comptime mode: ExecMode,
        patch: *trace.EntryPatch,
        slot: u16,
        closure: *const function.Closure,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        pc: usize,
        ct: *trace.Trace,
        anchor_pc: u32,
        first: EntryDirective,
    ) EntryDirective {
        var dead: WalkDead = .{};
        var visited: [trial_visited_cap]*trace.Trace = undefined;
        visited[0] = ct;
        var wctx: TrialWalkCtx = .{
            .visited = visited[0..1],
            .dead = &dead,
        };
        return self.finishPatchedWalk(mode, patch, slot, closure, proto, regs, base, pc, anchor_pc, true, &visited, &wctx, first, false);
    }

    /// Doc 87 §5.6: the settled test of a loop patch site, asked by
    /// `enterLoopPatch` before anything else.
    ///
    /// `fast_block == 0` is the dispatch half of the §R1-5 bypass set in one
    /// word (recording, the pending exit and replay anchors, `suspend_ctl`,
    /// safepoint lines) and the two frame-link requests
    /// `tryArmFrameLinks` would place. With no exec log and no coverage as
    /// well, the bypass set is known false and `safe_to_arm` known true.
    /// The word's other bits (the pending call and return anchors, a
    /// published final cut) are no bypass condition; refusing on them is
    /// only conservative, and the long form then decides as it always did.
    inline fn loopSettled(self: *Vm) bool {
        const ts = &self.trace;
        if (ts.fast_block != 0 or ts.config.record_exec_log or ts.config.coverage) return false;
        if (std.debug.runtime_safety) {
            std.debug.assert(ts.fast_block == self.fastBlockReference());
            std.debug.assert(!(ts.isRecording() or self.suspend_ctl != null or
                self.record_safepoint_lines or ts.pending_exit_anchor != null or
                ts.pending_replay_anchor != null));
            std.debug.assert(ts.pending_ret_cont_arm == null and ts.pending_call_head_arm == null);
        }
        return true;
    }

    /// Doc 87 §5.6: whether a settled loop-patch entry takes the loop lane,
    /// and on which page. The lane runs `enterSelectedTrace`'s native entry
    /// with the steps that `loopSettled` and the lines below prove idle left
    /// out; each line names the step it stands for. What the run then
    /// returned is tested after it (`loopLaneLeanDone`), not here, so the
    /// gate asks nothing about regions, links or promoted sets.
    inline fn loopLaneGate(self: *Vm, ct: *trace.Trace) ?*const nativegen.CompiledTrace {
        const ts = &self.trace;
        const refusal: LoopLaneRefusal = refused: {
            // `nativeFor`: the lane enters a page that exists. One that
            // does not yet is compiled by the walk's entry.
            if (!ts.config.native_codegen or ct.native != .compiled) break :refused .no_page;
            const nt = &ct.native.compiled;
            // The seed-hash decline reruns the entry on tier-1a, with the
            // VM-side seeding and the value frame `enterSelectedTrace` owns.
            if (nt.has_hash_seed) break :refused .hash_seed;
            // `tryArmSiblingHandoff` has a request to place at a selection.
            if (ts.pending_sibling_arm != null) break :refused .sibling_arm;
            // A loop root that ends at a host call is a one-shot episode
            // with its own lean entry (`enterHeadNativeQuiet`, doc 44).
            if (ct.code.endsInTerminal()) break :refused .terminal;
            // The knob comes last, so a run with the lane off logs the
            // refusals a run with it on does.
            if (!ts.config.loop_lane) return null;
            return nt;
        };
        ts.dbg("loop-lane refuse: pc={d} t={d} {s}", .{ ct.code.anchor.pc, ct.id, @tagName(refusal) });
        return null;
    }

    /// Why `loopLaneGate` sent a settled loop-patch entry to the long form
    /// (the `-Djit-debug` "loop-lane refuse:" line).
    const LoopLaneRefusal = enum { no_page, hash_seed, sibling_arm, terminal };

    /// The entry of a live loop patch on a taken back-edge, for `.jfor_loop`
    /// (and a `for_prep` over one) and `.jloop`. Null when the §R1-5 bypass
    /// set sends the back-edge through the ordinary epilogue instead.
    inline fn enterLoopPatch(
        self: *Vm,
        comptime mode: ExecMode,
        patch: *trace.EntryPatch,
        slot: u16,
        closure: *const function.Closure,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        npc: usize,
    ) ?EntryDirective {
        if (self.loopSettled()) {
            if (self.loopLaneGate(patch.trace)) |nt|
                return self.enterLoopLane(mode, patch, slot, nt, closure, proto, regs, base, npc);
        } else {
            self.trace.dbg("loop-lane refuse: pc={d} t={d} unsettled fast_block={x} exec_log={} coverage={}", .{
                patch.trace.code.anchor.pc,        patch.trace.id,             self.trace.fast_block,
                self.trace.config.record_exec_log, self.trace.config.coverage,
            });
            if (self.trace.isRecording() or self.suspend_ctl != null or
                self.record_safepoint_lines or self.trace.config.record_exec_log or
                self.trace.pending_exit_anchor != null or
                self.trace.pending_replay_anchor != null or
                self.trace.config.coverage)
            {
                // §R1-5 bypass set — live authoritative fields, no
                // maintained flag: the `runFastPath` `.full` set plus
                // exec-log and coverage. The caller takes the back-edge
                // through the ordinary epilogue with the canonical
                // instruction presented, so recording, coverage
                // attribution, `onBackEdge`, and trace closure all see
                // virgin behaviour.
                return null;
            }
        }
        // Patched entry: skip exactly the discovery/selection prefix
        // (hot-count probe, counters hashmap, trip computation,
        // isGated, walk, fingerprint — the native prologue's
        // fail-closed type check subsumes the fingerprint at entry,
        // per the B-4 discipline) and run the identical entry/receipt
        // routine the walk uses.
        return self.enterPatchedTrace(mode, patch, slot, closure, proto, regs, base, npc, false);
    }

    /// Doc 87 §5.6: the loop lane, the loop analog of the one-shot lane
    /// (doc 84) and the "loop-anchor quiet episode" doc 44 D9 left open. An
    /// admitted loop-patch entry runs its page directly: the same native
    /// call `enterSelectedTrace` makes, in ordinary or linked mode, with
    /// silent staging and exit-side permission as there.
    ///
    /// One result is consumed here, the one a loop visited from tier 0
    /// produces every time: the entered trace ran its numeric `for` to the
    /// end and left through the loop-done exit with nothing captured and
    /// nothing deferred (`loopLaneLeanDone`). For that result the shared
    /// consumers reduce to the receipt, the continuation arm and the mode
    /// choice below, and the walk tail to its strike reset and drain.
    /// Every other result is decoded and handed to the shared consumers
    /// unchanged (`finishLoopLane`), so the lane decides nothing they do
    /// not: with `config.loop_lane` off, the same program makes the same
    /// receipts in the same order.
    /// Doc 87 Phase 1: arm a Shape A glue recording when a numeric `for`
    /// loop-done exit has no enclosing back-edge in `proto` and can reach a
    /// `ret`. Called right after `maybeArmContinuation` left
    /// `pending_exit_anchor == null`.
    inline fn maybeArmGlueHere(self: *Vm, failed: *const trace.Trace, exit_instr: u32, proto: *const Proto, match: trace.GlueMatch) void {
        self.maybeArmGlueWithSrc(failed, exit_instr, proto, null, match);
    }

    /// Doc 89 §6.15 link contract part 3: the live call a glue lookup
    /// matches at the top frame, whose proto is `proto`. `blackout`: see
    /// `TraceState.findGlue`; only a run path passes it.
    inline fn findGlueHere(self: *Vm, proto: *const Proto, post_pc: u32, match: trace.GlueMatch, blackout: bool) trace.GlueLookup {
        const live = trace.LiveCall.fromFrames(self.frames[0..self.depth], proto.num_registers, self.frameWindow(0, stack_slots));
        return self.trace.findGlue(proto, post_pc, &live, match, blackout);
    }

    /// Doc 87 Phase 5b: walk up to `MAX_GLUE_POPS` live poppable ancestor
    /// frames from the current top callee, stopping at depth 0 or any
    /// vararg / protected / non-adjacent / `all_results` / u16-overflow boundary.
    fn collectGluePops(self: *const Vm, callee_nreg: u16) struct {
        pops: [trace.MAX_GLUE_POPS]trace.GluePop,
        pop_count: u8,
        reserved_shift: u16,
        frame_ctl_ok: bool,
        open_upvals: bool,
    } {
        var pops: [trace.MAX_GLUE_POPS]trace.GluePop = undefined;
        var pop_count: u8 = 0;
        var shift_sum: u32 = 0;
        if (self.depth < 2 or self.reg_top_pending) {
            return .{ .pops = pops, .pop_count = 0, .reserved_shift = 0, .frame_ctl_ok = false, .open_upvals = false };
        }
        const top = &self.frames[self.depth - 1];
        if (top.ctl.protect != .none or top.ctl.cont != .none) {
            return .{ .pops = pops, .pop_count = 0, .reserved_shift = 0, .frame_ctl_ok = false, .open_upvals = false };
        }
        var pi: usize = 0;
        while (pi < trace.MAX_GLUE_POPS and self.depth >= pi + 2) : (pi += 1) {
            const f = &self.frames[self.depth - 1 - pi];
            const p = &self.frames[self.depth - 2 - pi];
            if (pi > 0 and (f.in_flight or f.ctl.protect != .none or f.ctl.cont != .none)) break;
            if (p.in_flight or p.ctl.protect != .none or p.ctl.cont != .none) break;
            if (p.closure.proto.is_vararg) break;
            if (f.ret_count == bytecode.all_results) break;
            const sh: u16 = p.closure.proto.num_registers;
            if (f.base != p.base + sh) break;
            if (self.open_upvalue_ceiling > f.base) break;
            if (shift_sum + sh + callee_nreg > std.math.maxInt(u16)) break;
            pops[pi] = .{
                .parent_proto = p.closure.proto,
                .parent_resume_pc = @intCast(p.pc),
                .ret_dest = f.ret_dest,
                .ret_count = f.ret_count,
                .shift = sh,
            };
            shift_sum += sh;
            pop_count += 1;
        }
        return .{
            .pops = pops,
            .pop_count = pop_count,
            .reserved_shift = @intCast(shift_sum),
            .frame_ctl_ok = pop_count > 0,
            .open_upvals = false,
        };
    }

    inline fn maybeArmGlueWithSrc(self: *Vm, failed: *const trace.Trace, exit_instr: u32, proto: *const Proto, exit_src: ?trace.ExitKey, match: trace.GlueMatch) void {
        if (self.depth < 2 or !failed.code.isGlueSeed(exit_instr)) return;
        const collected = self.collectGluePops(proto.num_registers);
        if (collected.pop_count == 0) return;
        const frame = &self.frames[self.depth - 1];
        self.trace.maybeArmGlue(failed, exit_instr, proto, .{
            .pops = collected.pops,
            .pop_count = collected.pop_count,
            .reserved_shift = collected.reserved_shift,
            .callee_base = frame.base,
            .callee_call_seq = frame.call_seq,
            .frame_ctl_ok = collected.frame_ctl_ok,
            .open_upvals = collected.open_upvals,
            .exit_src = exit_src,
            .slab = self.frameWindow(0, stack_slots),
            .match = match,
        });
    }

    /// Doc 87 Phase 1/5b: check walls and pick the matching glue trace at
    /// `(proto, post_pc)`, returning the trace + `slot_bound` if runnable.
    /// Doc 89 §6.15 link contract part 3: the pick is the most-hit glue
    /// whose pops match, whose ancestor window is valid and, under a
    /// `.typed` match, whose entry contract fits that window
    /// (`TraceState.findGlue`); the walls below are the run's.
    fn selectRunnableGlue(
        self: *Vm,
        proto: *const Proto,
        post_pc: u32,
        safe_to_arm: bool,
        match: trace.GlueMatch,
    ) ?struct { gct: *trace.Trace, slot_bound: usize } {
        if (!self.trace.hasAnyGlueTraceAt(proto, post_pc)) return null;
        if (self.trace.config.record_exec_log) return null;
        if (self.depth < 2) {
            self.trace.glue_stats.declines.caller_mismatch +|= 1;
            return null;
        }
        const found = self.findGlueHere(proto, post_pc, match, !safe_to_arm);
        const gct = found.glue orelse {
            const gd = &self.trace.glue_stats.declines;
            switch (found.miss) {
                .none_at_pc, .caller => gd.caller_mismatch +|= 1,
                .adjacency => gd.adjacency +|= 1,
                .capacity => gd.capacity +|= 1,
                .blackout => gd.blackout +|= 1,
                .fingerprint => gd.fingerprint +|= 1,
            }
            return null;
        };
        const gm = &gct.code.glue.?;
        if (gm.push_count > gm.pop_count and self.depth + (gm.push_count - gm.pop_count) > max_call_depth) {
            self.trace.glue_stats.declines.capacity +|= 1;
            return null;
        }
        if (self.reg_top_pending) {
            self.trace.glue_stats.declines.frame_ctl +|= 1;
            return null;
        }
        var pi: usize = 0;
        while (pi < gm.pop_count) : (pi += 1) {
            const f = &self.frames[self.depth - 1 - pi];
            const p = &self.frames[self.depth - 2 - pi];
            if (f.ctl.protect != .none or f.ctl.cont != .none or (pi > 0 and f.in_flight) or
                p.in_flight or p.ctl.protect != .none or p.ctl.cont != .none)
            {
                self.trace.glue_stats.declines.frame_ctl +|= 1;
                return null;
            }
        }
        const lowest_popped = &self.frames[self.depth - gm.pop_count];
        if (self.open_upvalue_ceiling > lowest_popped.base) {
            self.trace.glue_stats.declines.open_upval +|= 1;
            return null;
        }
        if (self.next_call_seq > gm.lastEntrySequence()) {
            self.trace.glue_stats.declines.call_seq +|= 1;
            return null;
        }
        if (gct.code.requires_unicode_pin) std.debug.assert(self.unicode_version_pinned);
        // `findGlue` checked the adjacency, this window's capacity and
        // the blackout.
        const slot_bound: usize = gm.entrySlotBound(proto.num_registers);
        return .{ .gct = gct, .slot_bound = slot_bound };
    }

    /// Execute `gct` on tier 1a once the callee slab is already coherent at
    /// `post_pc`, performing the net `kR mC` frame motion on `.link` and returning
    /// `.resume_frame_motion` (or `.resume_tier0 = post_pc` on any decline).
    fn execGlueFlushed(self: *Vm, gct: *trace.Trace, slot_bound: usize, proto: *const Proto, post_pc: u32) EntryDirective {
        const gm = &gct.code.glue.?;
        const top_frame = &self.frames[self.depth - 1];
        const ancestor_idx: usize = self.depth - 1 - gm.pop_count;
        const ancestor = &self.frames[ancestor_idx];
        const glue_narrow = self.frameWindow(ancestor.base, slot_bound);
        var nat_elig = true;
        const glue_regs = switch (self.seedTraceInputs(&gct.code, ancestor.base, top_frame.closure, proto, glue_narrow, &nat_elig)) {
            .ok => |w| w,
            .decline => {
                self.trace.glue_stats.declines.seed +|= 1;
                return .{ .resume_tier0 = post_pc };
            },
        };
        // Doc 89 §6.15 link contract part 3: every caller selected `gct`
        // through a typed lookup on this slab, and a seed writes no slot
        // of the contract.
        if (std.debug.runtime_safety) std.debug.assert(gct.code.matchesFingerprint(glue_regs));
        const mark = self.trace.valuesMark();
        const gbuf = self.trace.valuesPush(gct.code.instrs.len) catch return .{ .resume_tier0 = post_pc };
        defer self.trace.valuesRelease(mark);
        self.trace.glue_stats.runs +|= 1;
        // Doc 89 §6.12: a glue trace's room is the entry frame's (its
        // `RoomAux` counts from the callee it returns from).
        const gres = irinterp.executeCtx(.{ .heap = self.heap, .room = self.roomAt(top_frame.base) }, &gct.code, glue_regs, gbuf);
        if (gres.exit_reason == .committed) {
            self.trace.stageExitFrames(&gres);
            self.trace.glue_stats.declines.guard_exit +|= 1;
            return self.resumeGlueRecord(gct, gres, false);
        }
        if (gres.exit_instr >= gct.code.instrs.len or gct.code.instrs[gres.exit_instr].op != .link) {
            if (std.debug.runtime_safety) self.trace.glue_probe.replay(gct.id, gres.exit_instr, top_frame.call_seq);
            self.trace.glue_stats.declines.guard_exit +|= 1;
            return .{ .resume_tier0 = post_pc };
        }
        gct.hit_count +|= 1;
        self.trace.glue_stats.hits +|= 1;
        const target_pc: u32 = @intCast(gct.code.instrs[gres.exit_instr].aux);
        var images: [trace_exec.MAX_INLINE_DEPTH]FrameRecord = undefined;
        for (gm.pushes[0..gm.push_count], 0..) |call, i| {
            const cl = Closure.fromHeader(self.regGet(ancestor.base + call.callee_slot).asHeap());
            std.debug.assert(cl.proto == call.callee_proto);
            self.trace.exit_frames.closures[i] = @intFromPtr(cl);
            images[i] = .{
                .proto_id = cl.proto.id,
                .proto = cl.proto,
                .closure = 0,
                .base_off = call.base_off,
                .caller_pc = call.call_pc + 1,
                .ret_dest = call.ret_dest,
                .ret_count = call.ret_count,
            };
        }
        return self.moveGlueFrames(gct, gm.pop_count, images[0..gm.push_count], target_pc, true);
    }

    /// With no live profit windows dropRegionActivation only clears the
    /// current context. Both ordinary returns and glue publish the surviving
    /// context immediately, so that store is dead. Census still sees each pop.
    inline fn returnNeedsRegionDrop(self: *const Vm) bool {
        return self.trace.regionProfitCount() != 0;
    }

    /// Slot writes have already happened relative to the terminal ancestor.
    /// Move only the real prefix named at this boundary, then install images.
    inline fn moveGlueFrames(self: *Vm, owner: *const trace.Trace, pops: u8, frames: []const FrameRecord, pc: u32, comptime link: bool) EntryDirective {
        const gm = &owner.code.glue.?;
        const ts = &self.trace;
        const origin = self.frames[self.depth - 1 - gm.pop_count].base;
        if (std.debug.runtime_safety) {
            std.debug.assert(pops <= gm.pop_count and self.frames[self.depth - 1].closure.proto == owner.code.anchor.proto);
            const expected = @import("trace_snapshot.zig").Survivor.resolve(owner.code.anchor.proto, gm.total_pop_shift, gm.pops[0..pops]);
            const survivor = self.frames[self.depth - 1 - pops];
            std.debug.assert(survivor.base == origin + expected.base and survivor.closure.proto == expected.proto);
        }
        // With no census and no live region window, dropping each activation
        // only invalidates a context that publishMotion immediately replaces.
        if (ts.glue == null and !self.returnNeedsRegionDrop()) {
            self.depth -= pops;
        } else for (gm.pops[0..pops]) |pop| {
            const f = &self.frames[self.depth - 1];
            if (ts.glue) |g| g.ret(self.glueFrame(self.depth), pop.return_pc, .{
                .dynamic = pop.dynamic,
                .vararg = f.closure.proto.is_vararg,
                .land_proto = pop.parent_proto,
                .land_pc = pop.parent_resume_pc,
            });
            ts.dropRegionActivation(f.call_seq);
            self.depth -= 1;
        }
        const root = &self.frames[self.depth - 1];
        self.stack_top = root.base + root.closure.proto.num_registers;
        if (!link) ts.frame_restore_pops +|= pops;
        if (frames.len != 0) return self.installFrameImages(frames, pc, origin, link);
        return self.publishMotion(pc);
    }

    /// Only the restored leaf is a continuation site. Never retry an
    /// earlier caller cursor after committing the intervening effects.
    fn resumeGlueRecord(self: *Vm, owner: *trace.Trace, result: trace_exec.ExecResult, comptime native: bool) EntryDirective {
        const ts = &self.trace;
        const exit = result.exit_instr;
        const si = result.snapshot_id;
        // Finalization validates the record and mergeEntryExits clears the
        // name on replay. Both executors stamp .committed only for an own
        // restoring exit, so no runtime policy choice depends on this check.
        ts.countCommittedRestore(owner, exit, si, native);
        ts.glue_committed_exits +|= 1;
        if (std.debug.runtime_safety) ts.glue_probe.receipt(result, native);
        const rec = owner.code.exit_snapshots[si - 1];
        const frames = owner.code.exit_frames[rec.frames_begin..][0..rec.frames_len];
        if (std.debug.runtime_safety and frames.len != 0) std.debug.assert(ts.exit_frames.snapshot_id == si);
        const directive = self.moveGlueFrames(owner, rec.pops, frames, rec.resume_pc, false);
        const leaf = &self.frames[self.depth - 1];
        if (rec.top != 0) self.setPendingTop(leaf.base + (rec.top - 1));
        if (std.debug.runtime_safety) ts.glue_probe.restore(owner.id, exit, si, rec.pops, rec.frames_len, leaf, rec.resume_pc);
        if (trace_exit_attach.committedExitWorked(&owner.code, exit)) self.noteGlueResume(leaf, rec.resume_pc);
        return directive;
    }

    inline fn noteGlueResume(self: *Vm, leaf: *CallFrame, pc: u32) void {
        const ts = &self.trace;
        const bit = trace.TraceState.FastBit;
        const blocked = bit.exit_anchor | bit.replay_anchor | bit.call_anchor | bit.ret_anchor |
            bit.vm_suspend | bit.vm_safepoint_lines | bit.recording | bit.jit_suspended;
        if (pc == 0 or leaf.in_flight or self.reg_top_pending or ts.fast_block & blocked != 0 or ts.config.record_exec_log) return;
        const proto = leaf.closure.proto;
        std.debug.assert(!bytecode.isMultretConsumer(proto.code[pc]));
        const img = self.cachedCodeFor(leaf, proto);
        ts.onRetResume(proto, pc, leaf.base, leaf.call_seq, img);
    }

    /// Doc 87 Phase 1: execute a committed Shape A glue trace on tier 1a from
    /// a productive numeric-`for` loop-done exit (flushing the final iteration
    /// first).
    /// Doc 89 §6.15 link contract part 3: the callee's slots hold the
    /// header's values until the flush, so a glue's contract can only be
    /// read after it. Some glue must match the call's pops and validity
    /// for the flush to run; then every valid sibling is reconsidered and
    /// the most-hit one the flushed state fits runs. With none, tier 0
    /// resumes past the loop over the flushed slab, and a recording of a
    /// sibling that fits may start there.
    noinline fn tryRunGlueTier1a(
        self: *Vm,
        comptime mode: ExecMode,
        final: *const trace.Trace,
        result: trace_exec.ExecResult,
        proto: *const Proto,
        callee_regs: RegWindow,
        buf: []Value,
        safe_to_arm: bool,
    ) ?EntryDirective {
        if (!final.code.isNumericForLoopDoneGuard(result.exit_instr)) return null;
        const post_pc = trace.guardExitPc(final.code.instrs[result.exit_instr]) orelse return null;
        if (!self.trace.hasAnyGlueTraceAt(proto, post_pc)) return null;
        if (self.trace.config.record_exec_log or self.depth < 2) return null;
        if (self.findGlueHere(proto, post_pc, .untyped, false).glue == null) return null;
        if (!irinterp.flushNumericForLoopDone(&final.code, callee_regs, buf, result.exit_instr)) return null;
        if (self.selectRunnableGlue(proto, post_pc, safe_to_arm, .typed)) |sel|
            return self.execGlueFlushed(sel.gct, sel.slot_bound, proto, post_pc);
        if (self.trace.pending_exit_anchor == null) {
            self.maybeArmGlueHere(final, result.exit_instr, proto, .typed);
            if (self.trace.pending_exit_anchor != null and mode == .fast)
                return .{ .switch_mode_at = post_pc };
        }
        return .{ .resume_tier0 = post_pc };
    }

    /// Doc 87 Phase 1: handle a `ChainResult.glue_exit` (where `runLinkedBurst`
    /// already flushed the exiting loop's final iteration so the slab is
    /// coherent at `ge.post_pc`). Runs a matching glue trace on tier 1a or arms
    /// one if none exists for this caller.
    noinline fn finishChainGlueExit(
        self: *Vm,
        comptime mode: ExecMode,
        comptime tier: trace.ChainTier,
        chain: trace.ChainResult,
        proto: *const Proto,
        safe_to_arm: bool,
        fallback_pc: usize,
    ) EntryDirective {
        if (chain.glue_exit) |ge| {
            if (tier == .ir) {
                if (self.selectRunnableGlue(proto, ge.post_pc, safe_to_arm, .typed)) |sel| {
                    return self.execGlueFlushed(sel.gct, sel.slot_bound, proto, ge.post_pc);
                }
            }
            if (self.trace.pending_exit_anchor == null) {
                self.maybeArmGlueHere(ge.trace, ge.exit_instr, proto, .typed);
                if (self.trace.pending_exit_anchor != null and mode == .fast)
                    return .{ .switch_mode_at = ge.post_pc };
            }
        }
        return .{ .resume_tier0 = fallback_pc };
    }

    /// Doc 87 Phase 2: consume a native episode that crossed one or more Shape A
    /// glue traces (either `pushed_frames > 0` from a loop entry, or a multi-row
    /// ledger whose suffix touched a glue trace that declined/deopted before
    /// moving frames). Accounts every row, arms any unarmed glue boundary, and
    /// returns `.resume_frame_motion` at the exact coherent PC of `vm.frames[depth-1]`.
    /// Doc 87 Phase 4: when a native silent or multi-row burst ends on a
    /// numeric-`for` loop-done guard (common when a helper loop has internal
    /// exit-side arms or a doc-88 resident silent set, e.g. `resident_many`,
    /// `resident_alternate`, `records_script`), arm or link a Shape A glue.
    /// Returns true if a glue recording was armed (caller in `.fast` mode must
    /// switch up to `.full`).
    fn maybeArmContinuationAfterDispatcherBurst(
        self: *Vm,
        result: trace_exec.ExecResult,
        proto: *const Proto,
        resume_pc: u32,
    ) bool {
        if (result.ledger_len == 0) return false;
        const ts = &self.trace;
        if (ts.pending_exit_anchor != null) return false;
        const last = ts.ledger_scratch[result.ledger_len - 1];
        if (last.outcome == .yielded) return false;
        if (last.kind != .loop_done_linked) return false;
        const owner = ts.traceById(last.id) orelse return false;
        if (owner.code.anchor.proto != proto or owner.code.isGlue()) return false;
        if (last.exit == std.math.maxInt(u32) or last.exit >= owner.code.instrs.len) return false;
        const post_pc = trace.guardExitPc(owner.code.instrs[last.exit]) orelse return false;
        if (resume_pc != post_pc) return false;
        ts.maybeArmContinuation(owner, last.exit, proto);
        return ts.pending_exit_anchor != null;
    }

    fn maybeArmGlueAfterDispatcherBurst(
        self: *Vm,
        result: trace_exec.ExecResult,
        proto: *const Proto,
        safe_to_arm: bool,
    ) bool {
        if (result.ledger_len == 0 or self.depth < 2) return false;
        const ts = &self.trace;
        if (ts.pending_exit_anchor != null) return false;
        const last = ts.ledger_scratch[result.ledger_len - 1];
        if (last.kind != .deopt and last.kind != .loop_done_linked) return false;
        const owner = ts.traceById(last.id) orelse return false;
        if (owner.code.isGlue()) return false;
        if (last.exit == std.math.maxInt(u32) or last.exit >= owner.code.instrs.len) return false;
        if (!owner.code.isNumericForLoopDoneGuard(last.exit)) return false;
        const post_pc = trace.guardExitPc(owner.code.instrs[last.exit]) orelse return false;
        // Doc 89 §6.15 link contract part 3: a linked loop-done flushed the
        // final iteration, so its slab fits or misfits a glue's contract;
        // a `.deopt` one still holds the header's values.
        const match: trace.GlueMatch = if (last.kind == .loop_done_linked) .typed else .untyped;
        if (self.findGlueHere(proto, post_pc, match, false).glue) |gct| {
            ts.armGlueLoopDoneLink(owner, last.exit, post_pc, gct, safe_to_arm);
            ts.armGlueTerminalLink(gct, safe_to_arm);
            return false;
        }
        self.maybeArmGlueHere(owner, last.exit, proto, match);
        return ts.pending_exit_anchor != null;
    }

    /// Doc 87: after a glue burst ends in `owner`'s numeric-`for` loop-done
    /// exit at `post_pc` inside a callee, link that exit to the glue that
    /// returns to this caller, or arm one to be recorded there.
    /// Doc 89 §6.15 link contract part 3: `match` is `.typed` after a
    /// linked loop-done (flushed) and `.untyped` after a `.deopt` one.
    fn armGlueAfterLoopDone(self: *Vm, owner: *trace.Trace, exit: u32, post_pc: u32, safe_to_arm: bool, match: trace.GlueMatch) void {
        if (self.depth < 2) return;
        const ts = &self.trace;
        const cur_proto = owner.code.anchor.proto;
        if (self.findGlueHere(cur_proto, post_pc, match, false).glue) |gct| {
            ts.armGlueLoopDoneLink(owner, exit, post_pc, gct, safe_to_arm);
            ts.armGlueTerminalLink(gct, safe_to_arm);
        } else {
            self.maybeArmGlueHere(owner, exit, cur_proto, match);
        }
    }

    noinline fn consumeGlueBurst(
        self: *Vm,
        comptime mode: ExecMode,
        ct: *trace.Trace,
        result: trace_exec.ExecResult,
        safe_to_arm: bool,
    ) EntryDirective {
        const ts = &self.trace;
        if (self.depth > 0) ts.setRegionContext(self.depth, self.frames[self.depth - 1].call_seq);
        self.syncRegionCallerContext();

        // Doc 87 Phase 5c: snapshot the silent terminal edge before draining so
        // a first-time caller-miss suffix (`ledger_len == 1, .prologue_fail`)
        // still knows which parent exit jumped into the glue head.
        const silent_parent: ?struct { parent: *trace.Trace, exit: u32, arm_kind: trace.ArmKind } = if (result.silent_active != 0 and result.silent_last_cell != 0) blk: {
            const owner_info = ts.silentCellOwner(result.silent_last_cell) orelse break :blk null;
            const e = owner_info.set.edges[owner_info.phase];
            break :blk .{ .parent = e.parent, .exit = e.exit, .arm_kind = e.arm_kind };
        } else null;

        // Doc 87 Phase 4 (R-b): drain any silent prefix (promoted caller-keyed
        // glue ring or internal resident set) before walking suffix ledger rows.
        if (result.silent_active != 0) {
            const silent_resume_pc = ts.drainGlueSilentPrefix(result);
            var provenance: trace.TraceState.NativeCallProvenance = .{};
            ts.captureNativeCallProvenance(
                .dispatcher_root,
                result,
                ts.ledger_scratch[0..result.ledger_len],
                &provenance,
            );
            ts.settleNativeCallProvenance(&provenance, safe_to_arm);
            if (result.ledger_len == 0) {
                ts.drainPendingRegionRebuild();
                ts.applyPendingDisarms();
                return self.resumeTopFrameAt(mode, silent_resume_pc, null, safe_to_arm);
            }
        }

        if (result.ledger_len == 0) @panic("glue burst: empty ledger");
        const ledger = ts.ledger_scratch[0..result.ledger_len];
        // The ordinary dispatcher witness never sees this dedicated drain.
        if (std.debug.runtime_safety and ledger.len == trace_exec.LEDGER_CAP and ledger[ledger.len - 1].outcome == .yielded)
            ts.glue_probe.routes.yielded = true;
        if (comptime @import("jitdbg.zig").enabled) if (ts.config.debug_log) {
            ts.dbg("glue-burst: ct={d} pushed={d} popped={d} rows={d} silent={} exit_reason={s}", .{
                ct.id, result.pushed_frames, result.popped_frames, ledger.len, result.silent_active != 0, @tagName(result.exit_reason),
            });
            for (ledger, 0..) |row, ri| {
                ts.dbg("glue-burst:   [{d}] id={d} kind={s} exit={d} cum={d} outcome={s}", .{
                    ri, row.id, @tagName(row.kind), row.exit, row.cum, @tagName(row.outcome),
                });
            }
        };
        var prev_cum: usize = if (result.silent_active != 0) @intCast(result.silent_cum) else 0;
        var last_local: usize = 0;
        // Doc 89 §6.13 (Phase 4): the resume pc of a terminal `.committed`
        // row (a glue `.link` armed into a committed loop root whose guard
        // then restored its record).
        var committed_resume: ?u32 = null;
        for (ledger, 0..) |row, i| {
            const owner = ts.traceById(row.id) orelse @panic("glue burst: row owner did not resolve");
            const seg_local: usize = row.cum - prev_cum;
            prev_cum = row.cum;
            last_local = seg_local;
            const dest: trace.RegionDestination = if (i + 1 < ledger.len)
                .{ .known_trace = ledger[i + 1].id }
            else
                .deferred;
            const exit_key: ?trace.ExitKey = if (row.exit != std.math.maxInt(u32))
                .{ .trace_id = row.id, .exit_instr = row.exit }
            else
                null;
            // When frames moved (`pushed_frames > 0`), `frames[depth - 1].call_seq`
            // is the final callee's seq, not earlier popped callees'. Only
            // `caller_keyed` regions (keyed on the invariant parent frame) may
            // be accounted across moved-frame rows.
            const allow_region = result.pushed_frames == 0 or
                (exit_key != null and blk: {
                    for (ts.classifyExit(exit_key.?)) |rid| {
                        if (ts.region_policy.region_defs.getPtr(rid)) |d| {
                            if (d.caller_keyed) break :blk true;
                        }
                    }
                    break :blk false;
                }) or
                (ts.region_policy.callerContext() != null and blk: {
                    const cctx = ts.region_policy.callerContext().?;
                    if (ts.activeRegionFor(cctx.call_seq)) |ak| {
                        if (ts.region_policy.region_defs.getPtr(ak.region_id)) |d| {
                            if (d.caller_keyed) break :blk true;
                        }
                    }
                    break :blk false;
                });
            if (owner.code.isGlue()) {
                switch (row.kind) {
                    .link_terminal => {
                        if (allow_region) _ = ts.accountRegionProfit(exit_key, 0, dest);
                        owner.hit_count +|= 1;
                        ts.glue_stats.runs +|= 1;
                        ts.glue_stats.hits +|= 1;
                        ts.accountTraceRun(owner, 1);
                        trace.TraceState.accountCandidateCharge(owner, .entered);
                    },
                    .deopt, .committed => {
                        // The armer refuses all body transfers from a glue;
                        // the restore tail stamps its own exit and snapshot
                        // and returns, never yields or follows a jump slot.
                        // These are witnesses, not release routing decisions.
                        if (std.debug.runtime_safety and row.kind == .committed) {
                            std.debug.assert(i + 1 == ledger.len and row.outcome == .normal and row.reason == .committed);
                            std.debug.assert(row.id == result.final_trace_id and row.exit == result.exit_instr and result.exit_reason == .committed);
                            std.debug.assert(result.snapshot_id != 0 and owner.code.instrs[row.exit].snap == result.snapshot_id);
                        }
                        if (allow_region) _ = ts.accountRegionProfit(exit_key, 0, dest);
                        ts.glue_stats.runs +|= 1;
                        ts.glue_stats.declines.guard_exit +|= 1;
                    },
                    .seed_hash_decline, .seed_capacity_decline, .seed_mismatch_decline => {
                        ts.glue_stats.declines.seed +|= 1;
                    },
                    .prologue_fail => {},
                    else => {},
                }
            } else {
                switch (row.kind) {
                    .loop_done_linked => {
                        const done_iters = if (seg_local > 0) seg_local else 1;
                        const consumed = if (allow_region) ts.accountRegionProfit(exit_key, 1, dest) else false;
                        ts.accountLedgerRow(owner, done_iters, std.math.maxInt(u32), consumed, .entered);
                    },
                    .deopt => {
                        const consumed = if (allow_region) ts.accountRegionProfit(exit_key, seg_local, dest) else false;
                        const ends_link = owner.code.instrs.len != 0 and
                            owner.code.instrs[owner.code.instrs.len - 1].op == .link;
                        const is_intermediate_handoff = i + 1 < ledger.len;
                        if ((is_intermediate_handoff or ends_link) and seg_local == 0) {
                            // Mirror `replayLedger`: an intermediate sibling
                            // handoff handed off cleanly (not a failed burst),
                            // and a `.link`-closed exit-side continuation is
                            // never entered by the anchor walk — neither strikes.
                            ts.accountTraceRun(owner, 0);
                            trace.TraceState.accountCandidateCharge(owner, .entered);
                        } else {
                            ts.accountLedgerRow(owner, seg_local, row.exit, consumed, .entered);
                        }
                    },
                    .exit_side => ts.consumeGlueExitSideRow(owner, row, seg_local, allow_region, dest),
                    .link_terminal => {
                        const consumed = if (allow_region) ts.accountRegionProfit(exit_key, 0, dest) else false;
                        if (seg_local > 0) ts.accountLedgerRow(owner, seg_local, std.math.maxInt(u32), consumed, .entered);
                    },
                    .prologue_fail => {
                        const consumed = if (allow_region) ts.accountRegionProfit(null, 0, dest) else false;
                        ts.accountLedgerRow(owner, 0, std.math.maxInt(u32), consumed, .entry_refusal);
                    },
                    .committed => committed_resume = ts.consumeGlueCommittedRow(owner, row, i + 1 == ledger.len, seg_local, allow_region, dest),
                    else => if (seg_local > 0) {
                        ts.accountTraceRun(owner, seg_local);
                        trace.TraceState.accountCandidateCharge(owner, .entered);
                    },
                }
            }
        }
        // Doc 87 Phase 4 (R-b): run silent promotion (including dormant
        // admission on Burst 1 and resident spanning promotion) on full-cap
        // yielded glue bursts, then flush any deferred topology/disarm work.
        if (safe_to_arm) {
            ts.considerSilentPromotion(ledger);
            ts.drainPendingRegionRebuild();
            ts.applyPendingDisarms();
        }
        const last = ledger[ledger.len - 1];
        const last_owner = ts.traceById(last.id) orelse @panic("glue burst: last owner did not resolve");
        if (last_owner.code.isGlue()) {
            if (last.kind == .committed) return self.resumeGlueRecord(last_owner, result, true);
            if (std.debug.runtime_safety and last.kind == .deopt) ts.glue_probe.replay(last_owner.id, last.exit, self.frames[self.depth - 1].call_seq);
            if (last.kind == .link_terminal) {
                const target_pc: usize = @intCast(last_owner.code.instrs[last.exit].aux);
                if (last.outcome != .yielded) ts.armGlueTerminalLink(last_owner, safe_to_arm);
                return .{ .resume_frame_motion = target_pc };
            }
            const post_pc = last_owner.code.anchor.pc;
            // A glue prologue decline (e.g. second caller mismatch) leaves the
            // old callee frame intact at `post_pc`; arm a sibling glue for the
            // actual caller if none exists yet.
            if (last.kind == .prologue_fail) {
                const motion_held = self.noteGluePrologueDecline(last_owner, result);
                var prev_owner: ?*trace.Trace = null;
                var prev_exit: u32 = 0;
                var prev_is_exit_side = false;
                if (ledger.len >= 2) {
                    const prev = ledger[ledger.len - 2];
                    if (prev.kind == .loop_done_linked or prev.kind == .exit_side) {
                        prev_owner = ts.traceById(prev.id);
                        prev_exit = prev.exit;
                        prev_is_exit_side = prev.kind == .exit_side;
                    }
                } else if (silent_parent) |sp| {
                    if (sp.arm_kind == .loop_done_linked or sp.arm_kind == .exit_side) {
                        prev_owner = sp.parent;
                        prev_exit = sp.exit;
                        prev_is_exit_side = sp.arm_kind == .exit_side;
                    }
                }
                if (prev_owner) |po| {
                    const cur_proto = last_owner.code.anchor.proto;
                    // Doc 89 §6.15 link contract part 3: a decline at the
                    // motion permission read no state, so the typed search
                    // for a sibling waits for a decline that did.
                    if (self.depth >= 2 and !motion_held) {
                        ts.glue_stats.sibling_searches +|= 1;
                        if (self.findGlueHere(cur_proto, post_pc, .typed, false).glue) |gct| {
                            if (gct != last_owner) {
                                if (prev_is_exit_side) {
                                    ts.armExitSide(po, prev_exit, gct, safe_to_arm);
                                } else {
                                    ts.armGlueLoopDoneLink(po, prev_exit, post_pc, gct, safe_to_arm);
                                }
                                ts.armGlueTerminalLink(gct, safe_to_arm);
                            }
                        } else {
                            const exit_src: ?trace.ExitKey = if (prev_is_exit_side)
                                .{ .trace_id = po.id, .exit_instr = prev_exit }
                            else
                                null;
                            self.maybeArmGlueWithSrc(po, prev_exit, cur_proto, exit_src, .typed);
                        }
                    }
                }
            }
            return .{ .resume_frame_motion = post_pc };
        }
        switch (last.kind) {
            .loop_done_linked => {
                const post_pc = trace.guardExitPc(last_owner.code.instrs[last.exit]) orelse
                    @panic("glue burst: loop_done_linked without exit pc");
                if (last.outcome != .yielded) self.armGlueAfterLoopDone(last_owner, last.exit, post_pc, safe_to_arm, .typed);
                return .{ .resume_frame_motion = post_pc };
            },
            // Doc 89 §6.13 (Phase 4): the burst ran into a committed loop
            // root whose guard restored its record; the slab is coherent at
            // the record's resume pc (`consumeCommittedRow` above). A numeric
            // `for`'s loop-done record leaves at the post-loop pc, where glue
            // returning to the caller begins, as after a `.deopt` loop-done.
            .committed => {
                const p = committed_resume orelse @panic("glue burst: committed row was not consumed");
                // Doc 89 §6.15 item 4: the exit-side resume action first, on
                // the frame the burst left on top, as the `.exit_side` arm
                // below routes. Its glue arm owns the `depth >= 2` test.
                if (last.outcome != .yielded) {
                    const cur_frame = &self.frames[self.depth - 1];
                    const cur_proto = last_owner.code.anchor.proto;
                    const cur_regs = self.frameWindow(cur_frame.base, cur_proto.num_registers);
                    const term: trace.CommittedTerminal = .{ .trace = last_owner, .exit = last.exit, .completed = last_local };
                    if (self.resumeCommitted(mode, .native_only, .glue, term, cur_proto, cur_regs, cur_frame.base, safe_to_arm)) |d|
                        return withMotion(d);
                }
                if (self.depth >= 2) {
                    // A numeric `for`'s loop-done, or a `while`/`repeat` test
                    // whose continuation returns: record its glue here. Once
                    // committed, the glue revives the exit's exit-side route,
                    // which links it (§6.15 item 8: a loop-done no longer
                    // links through `.loop_done_linked`).
                    self.armAtCommittedResume(last_owner, last.exit, last_owner.code.anchor.proto, p, true);
                }
                return .{ .resume_frame_motion = p };
            },
            .exit_side => {
                if (last.outcome == .yielded) {
                    const p = last_owner.code.exitServePc(last.exit) orelse
                        @panic("glue burst: exit_side without resume pc");
                    ts.exit_side_yields +|= 1;
                    return self.resumeTopFrameAt(mode, p, null, safe_to_arm);
                }
                const cur_frame = &self.frames[self.depth - 1];
                const cur_proto = last_owner.code.anchor.proto;
                const cur_regs = self.frameWindow(cur_frame.base, cur_proto.num_registers);
                const d = self.consumeExitSideTerminal(mode, .{
                    .trace = last_owner,
                    .exit = last.exit,
                    .done = last_local + 1,
                }, cur_proto, cur_regs, cur_frame.base, safe_to_arm);
                return withMotion(d);
            },
            .deopt => {
                if (result.exit_reason == .exit_side and last.exit < last_owner.code.instrs.len and
                    last_owner.exitSideAt(last.exit).materializes())
                {
                    const cur_frame = &self.frames[self.depth - 1];
                    const cur_proto = last_owner.code.anchor.proto;
                    const cur_regs = self.frameWindow(cur_frame.base, cur_proto.num_registers);
                    const d = self.consumeExitSideTerminal(mode, .{
                        .trace = last_owner,
                        .exit = last.exit,
                        .done = last_local + 1,
                    }, cur_proto, cur_regs, cur_frame.base, safe_to_arm);
                    return withMotion(d);
                }
                if (last.exit < last_owner.code.instrs.len) {
                    if (last_owner.code.isNumericForLoopDoneGuard(last.exit)) {
                        const post_pc = trace.guardExitPc(last_owner.code.instrs[last.exit]) orelse 0;
                        if (post_pc != 0) self.armGlueAfterLoopDone(last_owner, last.exit, post_pc, safe_to_arm, .untyped);
                    } else {
                        ts.noteTakenExit(last_owner, last.exit, last_local, if (ts.exitSideNative()) .native_direct else .legacy);
                    }
                }
                return self.resumeAtOwnerEntry(mode, last_owner, last.outcome == .normal, safe_to_arm);
            },
            .link_terminal => {
                const target_pc: u32 = @intCast(last_owner.code.instrs[last.exit].aux);
                if (last.outcome != .yielded and safe_to_arm) {
                    // The root the `.link`'s close validated (`linkArmRoot`,
                    // doc 89 §6.15 item 8 round 14): a stable arm pick.
                    if (ts.linkArmRoot(last_owner, last_owner.code.anchor.proto, target_pc)) |inner| {
                        ts.armLinkTerminal(last_owner, inner, safe_to_arm);
                    }
                }
                return .{ .resume_frame_motion = target_pc };
            },
            else => return self.resumeAtOwnerEntry(mode, last_owner, last.kind == .prologue_fail, safe_to_arm),
        }
    }

    /// The glue burst's own end on the frame it left on top: resume there at
    /// `pc`, which a framed anchor's needs more than a dispatch
    /// (`resumeAtFramedAnchor`, doc 89 §6.19 E7).
    fn resumeTopFrameAt(self: *Vm, comptime mode: ExecMode, pc: u32, refused: ?*trace.Trace, safe_to_arm: bool) EntryDirective {
        if (!trace.isFramedAnchor(pc)) return .{ .resume_frame_motion = pc };
        const top = &self.frames[self.depth - 1];
        const proto = top.closure.proto;
        return withMotion(self.resumeAtFramedAnchor(mode, .native_only, pc, refused, proto, self.frameWindow(top.base, proto.num_registers), top.base, safe_to_arm, 0));
    }

    /// `resumeTopFrameAt` the entry of `owner`, the last trace of a glue
    /// burst; `refused`: a guard of its own failed there.
    fn resumeAtOwnerEntry(self: *Vm, comptime mode: ExecMode, owner: *trace.Trace, refused: bool, safe_to_arm: bool) EntryDirective {
        const pc = owner.code.anchor.pc;
        if (trace.isFramedAnchor(pc)) return self.resumeTopFrameAt(mode, pc, if (refused) owner else null, safe_to_arm);
        return .{ .resume_frame_motion = trace.entryPc(pc) };
    }

    /// `d` for a dispatch site whose native run moved frames: reload the top
    /// frame first.
    fn withMotion(d: EntryDirective) EntryDirective {
        return switch (d) {
            .resume_tier0, .switch_mode_at => |rpc| .{ .resume_frame_motion = rpc },
            .enter_loop_at => |e| .{ .enter_loop_at = .{ .header = e.header, .back_edge = e.back_edge, .motion = true } },
            else => d,
        };
    }

    /// Doc 87 Phase 3/4: cold-path attribution of an inline glue entry-wall
    /// decline (`prologue_fail`) into `glue_stats.declines.*`. Mirrors the
    /// exact wall order of `emitInlineGlueEnter` so `--jit-stats` stays
    /// exact at zero hot-path cost. The motion permission and the unicode
    /// pin are the wall's own report (`glue_motion_held`, doc 89 §6.15 link
    /// contract part 4): they read the episode's latched `glue_ok` and the
    /// ledger as the wall saw it, which the runtime can no longer recompute
    /// (the decline appended a row, and the burst's consumers have moved
    /// on). The rest are re-derived in the wall's order: depth, the per-pop
    /// walk, the entry contract, then the remaining walls. Returns whether
    /// the wall was the motion permission, after which the caller runs no
    /// sibling search: at the universal part every sibling gets the same
    /// verdict, and after the shape-specific part or the unicode pin the
    /// skip is policy.
    noinline fn noteGluePrologueDecline(self: *Vm, gct: *trace.Trace, result: trace_exec.ExecResult) bool {
        const gm = if (gct.code.glue) |*g| g else return false;
        const gd = &self.trace.glue_stats.declines;
        if (result.glue_motion_held) {
            gd.blackout +|= 1;
            return true;
        }
        if (self.depth < @as(usize, gm.pop_count) + 1) {
            gd.caller_mismatch +|= 1;
            return false;
        }
        var pi: usize = 0;
        while (pi < gm.pop_count) : (pi += 1) {
            const f = &self.frames[self.depth - 1 - pi];
            const p = &self.frames[self.depth - 2 - pi];
            const pop = gm.pops[pi];
            if (p.closure.proto != pop.parent_proto or
                p.pc != pop.parent_resume_pc or
                f.ret_dest != pop.ret_dest or
                f.ret_count != pop.ret_count)
            {
                gd.caller_mismatch +|= 1;
                return false;
            }
            if (f.base != p.base + pop.shift) {
                gd.adjacency +|= 1;
                return false;
            }
            if (f.ctl.protect != .none or f.ctl.cont != .none or (pi > 0 and f.in_flight) or
                (pi + 1 == gm.pop_count and (p.in_flight or p.ctl.protect != .none or p.ctl.cont != .none)))
            {
                gd.frame_ctl +|= 1;
                return false;
            }
        }
        const lowest_popped = &self.frames[self.depth - gm.pop_count];
        const ancestor = &self.frames[self.depth - 1 - gm.pop_count];
        // The walk proved the layout, so every contract slot (below the
        // pops' shift plus the callee's registers) lies in a live frame.
        if (self.trace.nativeFor(gct)) |gnt| {
            const contract = nativegen.boundary.GlueContract.init(&gct.code, gnt.seed_plan);
            const window = self.frameWindow(ancestor.base, gm.total_pop_shift + gct.code.anchor.proto.num_registers);
            if (!contract.fits(window)) {
                gd.fingerprint +|= 1;
                return false;
            }
        }
        if (gm.push_count > gm.pop_count and self.depth + (gm.push_count - gm.pop_count) > max_call_depth) {
            gd.capacity +|= 1;
            return false;
        }
        if (self.open_upvalue_ceiling > lowest_popped.base) {
            gd.open_upval +|= 1;
            return false;
        }
        const slot_bound: usize = gm.entrySlotBound(gct.code.anchor.proto.num_registers);
        if (ancestor.base + slot_bound > stack_slots) {
            gd.capacity +|= 1;
            return false;
        }
        if (self.next_call_seq > gm.lastEntrySequence()) {
            gd.call_seq +|= 1;
            return false;
        }
        // Remaining cause: descent_budget reached 0 or entry-type guard fail.
        gd.blackout +|= 1;
        return false;
    }

    /// Doc 87 Phase 2: handle a native linked loop-done exit when `driveChain`
    /// found no same-proto continuation. Because `final` ran in linked mode and
    /// ALREADY flushed its final iteration to `post_pc`, we MUST NEVER fall
    /// back to the loop header — always resume at `post_pc` (or run & arm the
    /// native glue trace from `post_pc`).
    noinline fn tryRunGlueNative(
        self: *Vm,
        comptime mode: ExecMode,
        final: *trace.Trace,
        result: trace_exec.ExecResult,
        proto: *const Proto,
        regs: RegWindow,
        safe_to_arm: bool,
    ) ?EntryDirective {
        if (!final.code.isNumericForLoopDoneGuard(result.exit_instr)) return null;
        if (!final.code.nativeLinkedLoopDone(result.exit_instr)) return null;
        const post_pc = trace.guardExitPc(final.code.instrs[result.exit_instr]) orelse return null;
        if (!self.trace.hasAnyGlueTraceAt(proto, post_pc)) return null;
        if (self.depth >= 2) {
            if (self.findGlueHere(proto, post_pc, .typed, false).glue) |gct| {
                if (self.trace.nativeFor(gct)) |gnt| {
                    self.trace.armGlueLoopDoneLink(final, result.exit_instr, post_pc, gct, safe_to_arm);
                    self.trace.armGlueTerminalLink(gct, safe_to_arm);
                    self.trace.prepareNativeEntry();
                    const gres = gnt.runCapturingLedger(regs, &self.trace.ledger_scratch, self.trace.silentStaging());
                    self.trace.stageExitFrames(&gres);
                    return self.consumeGlueBurst(mode, gct, gres, safe_to_arm);
                }
            } else {
                self.maybeArmGlueHere(final, result.exit_instr, proto, .typed);
                if (self.trace.pending_exit_anchor != null and mode == .fast)
                    return .{ .switch_mode_at = post_pc };
            }
        }
        return .{ .resume_tier0 = post_pc };
    }

    fn enterLoopLane(
        self: *Vm,
        comptime mode: ExecMode,
        patch: *trace.EntryPatch,
        slot: u16,
        nt: *const nativegen.CompiledTrace,
        closure: *const function.Closure,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        pc: usize,
    ) EntryDirective {
        const ts = &self.trace;
        const ct = patch.trace; // live pre-drain ⇒ valid (§R7-2)
        if (std.debug.runtime_safety) ts.loop_lane_entries +%= 1;
        // The entry lease (doc 63 §5.10) and the `executing` borrow (§5.8),
        // as `enterSelectedTrace` takes them. The lean arm gives them back
        // itself; any other result hands them to `finishLoopLane`.
        ts.raiseLease();
        const outer = ts.executing;
        ts.executing = ct;
        // Doc 26 D1 tripwire, as in the full path.
        if (ct.code.requires_unicode_pin) std.debug.assert(self.unicode_version_pinned);
        ts.entries +%= 1;
        if (self.trace.glue) |g| self.glueArrive(g, ct);
        // Doc 22 §B.1: the native page seeds itself from this ctx.
        self.prepareNativeEpisode(closure, proto, base);
        ts.native_entries +%= 1;
        // The full path's native call, step for step. These gate themselves
        // inline, so the lane runs them instead of proving them idle.
        const link_mode = nt.linked_loop_done_ok and ts.hasNativeLoopDoneLink(ct, proto);
        ts.prepareNativeEntry();
        const exit_side_ok = ts.exitSideNative();
        var nr: nativegen.NativeResult = undefined;
        nt.enterRaw(regs, &nr, link_mode, ts.silentStaging(), exit_side_ok);
        const local_done = self.loopLaneLeanDone(ct, nt, &nr, link_mode) orelse {
            if (self.loopLaneLeanCommitted(ct, &nr))
                return self.loopLaneCommittedExit(mode, patch, ct, nt, &nr, exit_side_ok, outer, proto, regs, base);
            return self.finishLoopLane(mode, patch, slot, ct, nt, &nr, link_mode, exit_side_ok, outer, closure, proto, regs, base, pc);
        };
        const ei = nr.exit_instr;
        if (std.debug.runtime_safety) {
            self.assertLoopLaneLean(ct, nt, &nr, exit_side_ok, local_done);
            ts.loop_lane_lean +%= 1;
        }
        // `consumeNativeEntryHead` for a result that moved no frame, never
        // was silent and has one row: the settlement of a call that
        // captured nothing (the lean test).
        var captured: trace.TraceState.NativeCallProvenance = undefined;
        captured.len = 0;
        ts.settleNativeCallProvenance(&captured, true);
        // `consumeEntryResult` for a loop-done exit of the entered trace
        // itself: its B-2b drain, the exit record, the receipt (a
        // numeric `for`'s loop-done exit is not counted as a taken exit,
        // and is one traversal of region work), the continuation arm.
        ts.drainProvenanceArms(true);
        ts.last_exit_instr = ei;
        ts.dbg("receipt: pc={d} t={d} link_mode={} local={d} exit={d} ledger_len={d} completed={d}", .{ ct.code.anchor.pc, ct.id, false, local_done, ei, nr.ledger_len, nr.completed });
        ts.onSideExitReceipt(ct, local_done, ei, 1, .deferred, .entered);
        ts.maybeArmContinuation(ct, ei, proto);
        if (ts.pending_exit_anchor == null) self.maybeArmGlueHere(ct, ei, proto, .untyped);
        // Tier 0 resumes at the header and replays the final trip. A
        // continuation recording that just armed starts from a `.full`
        // prologue; otherwise `.full` drops to `.fast` once nothing holds
        // it there (T3).
        var directive: EntryDirective = .{ .resume_tier0 = pc };
        if (ts.pending_exit_anchor != null) {
            if (mode == .fast) directive = .{ .switch_mode_at = pc };
        } else {
            // No prime-side want stood before the receipt (the lean test),
            // and only `noteTakenExit` raises one.
            if (std.debug.runtime_safety) std.debug.assert(ts.wants_prime_side == null);
            if (mode == .full and self.runFastPath()) directive = .{ .switch_mode_at = pc };
        }
        ts.executing = outer;
        ts.lowerLease();
        // `finishPatchedWalk` for a loop patch whose entry did not decline:
        // the strike reset in its §R6-1 place (the slot is stable, nothing
        // drained yet), then the drain.
        if (patch.live) patch.strikes = 0;
        if (ts.registry.entry_registry.entry_patch_dirty != 0) ts.drainEntryPatchWork();
        return directive;
    }

    /// Doc 87 §5.6: the lean test, asked of the raw result before anything
    /// is consumed. Returns the entered trace's own committed count when
    /// the shared consumers would take exactly the steps the lane's lean
    /// arm takes. Each line is the branch of theirs it decides.
    inline fn loopLaneLeanDone(
        self: *Vm,
        ct: *const trace.Trace,
        nt: *const nativegen.CompiledTrace,
        nr: *const nativegen.NativeResult,
        link_mode: bool,
    ) ?usize {
        const ts = &self.trace;
        // `consumeNativeEntryHead`: no pushed descent, no silent burst; a
        // scalar result, so no ledger replay either.
        if (nr.pushed_frames != 0 or nr.silent_active != 0 or nr.ledger_len > 1) return null;
        // An ordinary exit: no seed decline, no precise reason, no exit
        // adapter, no prologue failure.
        if (nr.exit_reason != @backingInt(trace_exec.ExitReason.normal)) return null;
        // A linked run's loop-done chains into its continuation.
        if (link_mode) return null;
        // The final trace is the entered one, still published.
        if (nr.final_trace_id != ct.id or ct.doomed) return null;
        // Its numeric `for` ran to the end: a commit-time fact of the exit
        // (never a terminal, never a source branch, never counted).
        const ei = nr.exit_instr;
        if (ei >= ct.code.instrs.len or !ct.code.isNumericForLoopDoneGuard(ei)) return null;
        // An `inline_effects` page's `.normal` exits are prologue failures.
        if (ct.code.inline_effects) return null;
        // Productive: a zero exit takes the penalty and the sibling chain.
        const local_done = nt.localCompleted(nr);
        if (local_done == 0) return null;
        // The settlement: nothing to capture, nothing deferred.
        if (!ts.nativeCallCapturesNothing() or !ts.settlementHeadIdle()) return null;
        // A standing prime-side want is consumed on the productive path.
        if (ts.wants_prime_side != null) return null;
        return local_done;
    }

    /// Doc 89 Phase 4: the lean test for a committed exit of the entered
    /// trace itself, asked of the raw result like `loopLaneLeanDone`. When
    /// it holds, `finishLoopLane` would take only `consumeEntryResult`'s
    /// committed arm; each line is the branch of the shared consumers it
    /// decides.
    inline fn loopLaneLeanCommitted(self: *Vm, ct: *const trace.Trace, nr: *const nativegen.NativeResult) bool {
        const ts = &self.trace;
        // `consumeNativeEntryHead`: no pushed descent, no silent burst, and
        // the exit's own row only (a fused span ending in a committed root
        // replays its prefix through `driveDispatcherLedger`).
        if (nr.pushed_frames != 0 or nr.silent_active != 0 or nr.ledger_len != 1) return false;
        if (nr.exit_reason != @backingInt(trace_exec.ExitReason.committed)) return false;
        // Doc 89 §6.17 P2: an `inline_effects` trace's committed exit takes
        // `consumeEntryResult`'s arm for it (a record of its may have zero
        // work, which `consumeCommittedExit` asserts against).
        if (ct.code.inline_effects) return false;
        // The final trace is the entered one, still published.
        if (nr.final_trace_id != ct.id or ct.doomed) return false;
        // The settlement: nothing to capture, nothing deferred.
        return ts.nativeCallCapturesNothing() and ts.settlementHeadIdle();
    }

    /// Doc 89 Phase 4: the loop lane's lean committed arm. The page's exit
    /// tail appended the exit's `.committed` row and `restoreExit` wrote its
    /// record, so the slab is coherent at the record's resume pc. These are
    /// the steps `finishLoopLane` takes for such a result (`loopLaneLeanCommitted`):
    /// the settlement of a call that captured nothing, `consumeEntryResult`'s
    /// head and its committed arm, then `finishPatchedWalk`'s tail for a
    /// loop patch whose entry did not decline. With committed exits the
    /// norm (D6), this is the loop lane's common exit, as the loop-done arm
    /// is for entry replay.
    fn loopLaneCommittedExit(
        self: *Vm,
        comptime mode: ExecMode,
        patch: *trace.EntryPatch,
        ct: *trace.Trace,
        nt: *const nativegen.CompiledTrace,
        nr: *const nativegen.NativeResult,
        exit_side_ok: bool,
        outer: ?*trace.Trace,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
    ) EntryDirective {
        const ts = &self.trace;
        if (std.debug.runtime_safety) {
            self.assertLoopLaneLeanCommitted(ct, nt, nr, exit_side_ok);
            ts.loop_lane_lean_committed +%= 1;
        }
        var captured: trace.TraceState.NativeCallProvenance = undefined;
        captured.len = 0;
        ts.settleNativeCallProvenance(&captured, true);
        ts.drainProvenanceArms(true);
        ts.last_exit_instr = nr.exit_instr;
        // The local count: a peeled page's run-once iteration is counted
        // only by `localCompleted` (doc 89 §6.14). A lean entry is direct
        // (`entry_rbx == 0`), so any other page's raw count is its own.
        const local = if (nt.peeled) nt.localCompleted(nr) else nr.completed;
        if (std.debug.runtime_safety) std.debug.assert(local == nt.localCompleted(nr));
        const committed = self.consumeCommittedExit(ct, proto, nr.exit_instr, nr.snapshot_id, local);
        const resume_pc = committed.pc;
        // Doc 89 §6.18: the exit is inside an inlined call. Its closures are
        // still only in the raw result, which this lane never decodes, and
        // the resume action below needs them as the push does. The frames
        // go up while the lease holds the record they are read from.
        if (committed.framed) ts.stageExitClosures(nr.snapshot_id, &nr.exit_closures);
        if (committed.motion and !committed.routes) {
            const d = self.pushExitFrames(ct, nr.exit_instr, base);
            self.leaveLoopLane(patch, outer);
            return d;
        }
        // Doc 89 §6.15 item 4: the exit-side resume action, as the
        // dispatcher's committed arm runs it (`resumeCommitted`). Its own
        // return, so the common arm below never carries the routed
        // directive through a stack slot on every committed firing. `ct` is
        // the entered trace, so its proto is `proto`.
        if (committed.routes) {
            const safe_to_arm = self.suspend_ctl == null and !self.record_safepoint_lines;
            const d = self.resumeCommittedRouted(mode, .native_only, .direct, .{ .trace = ct, .exit = nr.exit_instr, .completed = local }, proto, regs, base, safe_to_arm);
            self.leaveLoopLane(patch, outer);
            return d;
        }
        // A recording armed at `resume_pc` starts from a `.full` prologue.
        var directive: EntryDirective = .{ .resume_tier0 = resume_pc };
        if (ts.pending_exit_anchor != null) {
            if (mode == .fast) directive = .{ .switch_mode_at = resume_pc };
        } else if (mode == .full and self.runFastPath()) {
            directive = .{ .switch_mode_at = resume_pc };
        }
        self.leaveLoopLane(patch, outer);
        return directive;
    }

    /// The loop lane's committed arm's settlement: the `executing` borrow
    /// and the entry lease back, then `finishPatchedWalk`'s strike reset and
    /// drain for a loop patch whose entry did not decline.
    inline fn leaveLoopLane(self: *Vm, patch: *trace.EntryPatch, outer: ?*trace.Trace) void {
        const ts = &self.trace;
        ts.executing = outer;
        ts.lowerLease();
        if (patch.live) patch.strikes = 0;
        if (ts.registry.entry_registry.entry_patch_dirty != 0) ts.drainEntryPatchWork();
    }

    /// Safe builds: the lean committed test against the decoded result the
    /// shared consumers read, and against the tests of theirs it stands for.
    fn assertLoopLaneLeanCommitted(
        self: *Vm,
        ct: *trace.Trace,
        nt: *const nativegen.CompiledTrace,
        nr: *const nativegen.NativeResult,
        exit_side_ok: bool,
    ) void {
        var row: [1]trace_exec.LedgerEntry = undefined;
        const r = nt.decodeRaw(nr, &row, exit_side_ok);
        std.debug.assert(r.pushed_frames == 0 and r.silent_active == 0 and r.ledger_len == 1);
        std.debug.assert(r.exit_reason == .committed and r.final_trace_id == ct.id);
        std.debug.assert(row[0].kind == .committed and row[0].outcome == .normal);
        std.debug.assert(row[0].id == ct.id and row[0].exit == r.exit_instr);
        std.debug.assert(self.trace.traceById(ct.id) == ct);
        std.debug.assert(ct.code.deopt_mode == .committed and !ct.code.inline_effects);
        std.debug.assert(r.exit_instr < ct.code.instrs.len and ct.code.instrs[r.exit_instr].op != .terminal);
    }

    /// Safe builds: the lean test against the decoded result the shared
    /// consumers read, and against the tests of theirs it stands for.
    fn assertLoopLaneLean(
        self: *Vm,
        ct: *trace.Trace,
        nt: *const nativegen.CompiledTrace,
        nr: *const nativegen.NativeResult,
        exit_side_ok: bool,
        local_done: usize,
    ) void {
        const ts = &self.trace;
        var row: [1]trace_exec.LedgerEntry = undefined;
        const r = nt.decodeRaw(nr, &row, exit_side_ok);
        std.debug.assert(r.pushed_frames == 0 and r.silent_active == 0 and r.ledger_len == 1);
        std.debug.assert(r.exit_reason == .normal and r.final_trace_id == ct.id);
        std.debug.assert(r.local_completed == local_done and local_done > 0);
        std.debug.assert(ts.traceById(ct.id) == ct);
        const ei = r.exit_instr;
        std.debug.assert(ei < ct.code.instrs.len and ct.code.instrs[ei].op != .terminal);
        std.debug.assert(trace.anchorKind(ct.code.anchor.pc) == .loop);
        std.debug.assert(!ct.code.inline_effects);
        std.debug.assert(trace.isLoopDoneGuardIndex(ct, ei));
        std.debug.assert(!ts.isSourceBranchGuardExit(ct, ei));
    }

    /// The loop lane's other results: decoded as the full path's native
    /// call decodes them, then through the shared consumers and the shared
    /// walk tail from the state `enterPatchedTrace` would have after the
    /// same entry (the incumbent visited, nothing dead). Takes over the
    /// lane's lease and its `executing` borrow (`outer` is the borrow to
    /// restore), which end where `enterSelectedTrace`'s do: before the walk
    /// tail.
    noinline fn finishLoopLane(
        self: *Vm,
        comptime mode: ExecMode,
        patch: *trace.EntryPatch,
        slot: u16,
        ct: *trace.Trace,
        nt: *const nativegen.CompiledTrace,
        nr: *const nativegen.NativeResult,
        link_mode: bool,
        exit_side_ok: bool,
        outer: ?*trace.Trace,
        closure: *const function.Closure,
        proto: *const Proto,
        regs: RegWindow,
        base: usize,
        pc: usize,
    ) EntryDirective {
        const ts = &self.trace;
        // Read before the lease is lowered: a trace retired during the
        // entry is destroyed by then.
        const anchor_pc = ct.code.anchor.pc;
        var dead: WalkDead = .{};
        var visited: [trial_visited_cap]*trace.Trace = undefined;
        visited[0] = ct;
        var wctx: TrialWalkCtx = .{
            .visited = visited[0..1],
            .dead = &dead,
        };
        const first: EntryDirective = blk: {
            defer ts.lowerLease();
            defer ts.executing = outer;
            const result = nt.decodeRaw(nr, &ts.ledger_scratch, exit_side_ok);
            ts.stageExitFrames(&result);
            if (self.consumeNativeEntryHead(mode, ct, proto, regs, base, pc, &wctx, result, true)) |d| break :blk d;
            // `loopLaneGate` refused a page with a hash seed, the only one
            // whose prologue raises this decline.
            std.debug.assert(!(result.ledger_len <= 1 and result.exit_reason == .seed_hash_decline));
            // A native entry runs on the narrow window and has no value
            // frame.
            break :blk self.consumeEntryResult(mode, ct, proto, regs, regs, base, pc, &wctx, result, true, link_mode, &.{}, true);
        };
        return self.finishPatchedWalk(mode, patch, slot, closure, proto, regs, base, pc, anchor_pc, true, &visited, &wctx, first, false);
    }

    /// Doc 42: one `execImpl` invocation = build the chain state on THIS
    /// frame, enter the handler chain with an ordinary call, and translate its
    /// register-sized result back into `Error!ExecStep` (re-raising a parked
    /// error as a real Zig error, so `execWith`'s errdefers and every
    /// enclosing pcall behave exactly as before). The old labeled-switch loop
    /// is gone: control flow lives in the per-op handlers below, threaded by
    /// `@call(.always_tail)` through `dispatchTail`. Mode switches and
    /// suspension keep their old shape — the chain returns, this state dies,
    /// and the next invocation reloads from `CallFrame`.
    fn execImpl(self: *Vm, comptime mode: ExecMode, stop_depth: u32, entry_ctx: ?*coroutine.Thread) Error!ExecStep {
        const frame = &self.frames[self.depth - 1];
        const proto = frame.closure.proto;
        var st: ExecState = .{
            .vm = self,
            .frame = frame,
            .closure = frame.closure,
            .proto = proto,
            .code = self.cachedCodeFor(frame, proto), // doc 20 image
            .code_gen = self.trace.registry.entry_registry.image_gen,
            .base = frame.base,
            .regs = self.frameWindow(frame.base, proto.num_registers),
            .stop_depth = stopFor(self, entry_ctx, stop_depth),
            .step = undefined,
            .err = null,
            .entry_ctx = entry_ctx,
            .entry_stop = stop_depth,
        };
        self.trace.setRegionContext(self.depth, frame.call_seq);
        self.syncRegionCallerContext();
        const resuming = if (self.resume_at) |r| r.call_seq == frame.call_seq and r.pc == frame.pc else false;
        if (resuming) self.resume_at = null;
        const entry = if (resuming) resumeEntry(mode) else chainEntry(mode);
        switch (@call(.never_inline, entry, .{ &st, frame.pc, undefined, self, st.regs.tags, st.regs.payloads })) {
            .finished => return st.step,
            .suspended => return .suspended,
            .switch_mode => return .switch_mode,
            .yielded => return .yielded,
            .err => return st.err.?,
        }
    }

    /// Doc 42 §4.5: the op → handler map, one entry per opcode; the comptime
    /// density assert in `bytecode.zig` keeps this and the table index in
    /// lockstep. The handler bodies are the old `execImpl` arms moved verbatim
    /// under the five mechanical translation rules (§4.5): error edge → park;
    /// `continue :sw` → tail-dispatch; push/pop reload → `reloadTopFrame` +
    /// dispatch; resume-only → tail-dispatch at the resume pc (no re-resolve);
    /// `break :sw` → musttail into `backEdgeHandler`.
    fn handlerFor(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        return switch (op) {
            .load_nil, .load_bool, .load_int, .load_const, .move => opLoad(mode, op),
            .add, .sub, .mul, .add_rk, .sub_rk, .mul_rk, .add_kr, .sub_kr, .mul_kr => opBinNum(mode, op),
            .div, .div_rk, .div_kr => opDiv(mode, op),
            .idiv, .mod, .idiv_rk, .mod_rk, .idiv_kr, .mod_kr => opModIdiv(mode, op),
            .pow, .pow_rk, .pow_kr => opPow(mode, op),
            .band, .bor, .bxor, .shl, .shr, .sar, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => opBinBit(mode, op),
            .neg => opNeg(mode),
            .not => opNot(mode),
            .bnot => opBnot(mode),
            .len => opLen(mode),
            .concat => opConcat(mode),
            .tostr => opTostr(mode),
            .interp => opInterp(mode),
            .eq, .ne => opEqNe(mode, op),
            .eq_p, .ne_p => opEqP(mode, op),
            .eq_s, .ne_s => opEqS(mode, op),
            .eq_n, .ne_n => opEqN(mode, op),
            .lt, .le, .gt, .ge => opCompare(mode, op),
            .jlt, .jle, .jgt, .jge, .jlt_k, .jle_k, .jgt_k, .jge_k => opJOrder(mode, op),
            .jeq, .jeq_p, .jeq_s, .jeq_n => opJEq(mode, op),
            .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil => opJump(mode, op),
            .for_prep => opForPrep(mode),
            .for_loop => opForLoop(mode),
            .jfor_loop => opJForLoop(mode),
            .jloop => opJLoop(mode),
            .jfunc_head => opJFuncHead(mode),
            .jcont => opJCont(mode),
            .tfor_loop => opTForLoop(mode),
            .itern => opItern(mode),
            .new_table => opNewTable(mode),
            .get_index => opGetIndex(mode),
            .set_index => opSetIndex(mode),
            .get_field => opGetField(mode),
            .set_field => opSetField(mode),
            .get_index2 => opGetIndex2(mode),
            .set_index2 => opSetIndex2(mode),
            .set_list => opSetList(mode),
            .intrinsic => opIntrinsic(mode),
            .native_act => opNativeAct(mode),
            .get_global => opGetGlobal(mode),
            .set_global => opSetGlobal(mode),
            .def_global => opDefGlobal(mode),
            .closure => opClosure(mode),
            .get_upval => opGetUpval(mode),
            .set_upval => opSetUpval(mode),
            .close_upvalues => opCloseUpvalues(mode),
            .tbc => opTbc(mode),
            .tfor_prep => opTforPrep(mode),
            .close => opClose(mode),
            .ret_close => opRetClose(mode),
            .loop => opLoop(mode),
            .call => opCall(mode),
            .ret, .halt => opRet(mode),
            .vararg_first => opVarargFirst(mode),
            .vararg_len => opVarargLen(mode),
            .vararg_get => opVarargGet(mode),
            .vararg_spread => opVarargSpread(mode),
        };
    }

    // ---- loads & moves ---- (direct lane writes; no `Value` built)
    fn opLoad(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const a: usize = instr.a;
                switch (op) {
                    .load_nil => regs.setNil(a),
                    .load_bool => regs.setBool(a, instr.b != 0),
                    .load_int => regs.setInt(a, instr.aux),
                    .load_const => regs.set(a, st.proto.constants[instr.b]),
                    .move => regs.copy(a, instr.b),
                    else => unreachable,
                }
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    // ---- arithmetic (semantics live in arith.zig) ----
    // The hot both-int / both-float cases compute on the raw payload lanes
    // directly (no 16-byte `Value` materialized — the SoA win); every other
    // operand mix falls back to the exact `arith.*` + `arithMeta` path (mixed
    // promotion, `__add`/… metamethod, or a propagated error like
    // `DivisionByZero`). Numbers carry no metatable, so the common path never
    // touches dispatch. Doc 66 P3: each handler is built per opcode, register
    // form and constant forms alike, and reads its operands through
    // `arithOperands`; the lanes are the same for every shape.

    /// Doc 66 P3: an arithmetic or bitwise instruction's operands in source
    /// order, as raw lanes. The register form reads `R[b]` and `R[c]`; a
    /// constant form reads `R[b]` and the number constant `K[c]` on the side
    /// its shape names. The tags are read up front; the payloads stay behind
    /// pointers so each lane loads only what it uses, straight into the
    /// register it computes in (a float lane's load folds into `vdivsd`
    /// instead of passing through a general register: 3 instructions on `/`).
    /// Every lane reads its operands before it writes `R[a]`, which may be
    /// either of them.
    const ArithOperands = struct {
        lt: value.Tag,
        rt: value.Tag,
        lp: *const u64,
        rp: *const u64,

        inline fn lb(self: ArithOperands) u64 {
            return self.lp.*;
        }

        inline fn rb(self: ArithOperands) u64 {
            return self.rp.*;
        }

        inline fn lhs(self: ArithOperands) Value {
            return .{ .tag = self.lt, .payload = .{ .bits = self.lb() } };
        }

        inline fn rhs(self: ArithOperands) Value {
            return .{ .tag = self.rt, .payload = .{ .bits = self.rb() } };
        }

        inline fn bothInt(self: ArithOperands) bool {
            return self.lt == .int and self.rt == .int;
        }

        inline fn bothFloat(self: ArithOperands) bool {
            return self.lt == .float and self.rt == .float;
        }

        inline fn bothNumber(self: ArithOperands) bool {
            return (self.lt == .int or self.lt == .float) and (self.rt == .int or self.rt == .float);
        }

        /// A number operand as a float, as `Value.toFloat` converts it.
        inline fn lhsFloat(self: ArithOperands) f64 {
            return laneFloat(self.lt, self.lb());
        }

        inline fn rhsFloat(self: ArithOperands) f64 {
            return laneFloat(self.rt, self.rb());
        }

        /// The operands the other way round: `x > y` is `y < x`.
        inline fn swapped(self: ArithOperands) ArithOperands {
            return .{ .lt = self.rt, .rt = self.lt, .lp = self.rp, .rp = self.lp };
        }
    };

    inline fn laneFloat(t: value.Tag, bits: u64) f64 {
        return if (t == .int) @floatFromInt(@as(i64, @bitCast(bits))) else @bitCast(bits);
    }

    inline fn arithOperands(comptime shape: bytecode.ArithShape, st: *const ExecState, regs: RegWindow, instr: *const Instr) ArithOperands {
        switch (shape) {
            .rr => return .{ .lt = regs.tagAt(instr.b), .rt = regs.tagAt(instr.c), .lp = &regs.payloads[instr.b], .rp = &regs.payloads[instr.c] },
            .rk => {
                const k = &st.proto.constants[instr.c];
                return .{ .lt = regs.tagAt(instr.b), .rt = k.tag, .lp = &regs.payloads[instr.b], .rp = &k.payload.bits };
            },
            .kr => {
                const k = &st.proto.constants[instr.c];
                return .{ .lt = k.tag, .rt = regs.tagAt(instr.b), .lp = &k.payload.bits, .rp = &regs.payloads[instr.b] };
            },
        }
    }

    /// `arith`'s operation for register-form operator `base`.
    inline fn arithRaw(comptime base: bytecode.OpCode, lhs: Value, rhs: Value) arith.Error!Value {
        return switch (base) {
            .add => arith.add(lhs, rhs),
            .sub => arith.sub(lhs, rhs),
            .mul => arith.mul(lhs, rhs),
            .div => arith.div(lhs, rhs),
            .idiv => arith.floorDiv(lhs, rhs),
            .mod => arith.mod(lhs, rhs),
            .pow => arith.pow(lhs, rhs),
            .band => arith.band(lhs, rhs),
            .bor => arith.bor(lhs, rhs),
            .bxor => arith.bxor(lhs, rhs),
            .shl => arith.shl(lhs, rhs),
            .shr => arith.shr(lhs, rhs),
            .sar => arith.sar(lhs, rhs),
            else => comptime unreachable,
        };
    }

    /// `R[a] = lhs op rhs` through `arith` and the operator's metamethod:
    /// every handler's last resort. False when the metamethod got a frame
    /// (`metaCall`), whose return stores `R[a]` (`finishOp`).
    inline fn arithGeneric(self: *Vm, comptime base: bytecode.OpCode, regs: RegWindow, a: usize, o: ArithOperands) Error!bool {
        const lhs = o.lhs();
        const rhs = o.rhs();
        regs.set(a, (try self.arithMeta(arithRaw(base, lhs, rhs), @field(self.mm, @tagName(base)), lhs, rhs)) orelse return false);
        return true;
    }

    /// `+`, `-`, `*`: both-int (wrapping) and both-float lanes, then the
    /// mixed one (both as floats, as `arith.add` computes it), then `arith`.
    fn opBinNum(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const f = comptime bytecode.arithFormOf(op).?;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                if (binNum(regs, instr.a, arithOperands(f.shape, st, regs, instr), f.base))
                    return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
                // A non-number operand: `opArithMeta`, through `slowTail`.
                return slowTail(mode, st, pc, instr, vm, tags, payloads);
            }
        }.h;
    }

    /// `/`: always a float, so any two numbers divide on the lanes; anything
    /// else is `opArithMeta`, through `slowTail`.
    fn opDiv(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const f = comptime bytecode.arithFormOf(op).?;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const o = arithOperands(f.shape, st, regs, instr);
                @setFloatMode(.strict);
                if (o.bothFloat()) {
                    regs.setFloat(instr.a, @as(f64, @bitCast(o.lb())) / @as(f64, @bitCast(o.rb())));
                } else if (o.bothNumber()) {
                    regs.setFloat(instr.a, o.lhsFloat() / o.rhsFloat());
                } else {
                    return slowTail(mode, st, pc, instr, vm, tags, payloads);
                }
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// `^`: always a float, through the one `fmath.powRuntime` kernel
    /// `arith.pow` uses, so any two numbers take the lane.
    fn opPow(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const f = comptime bytecode.arithFormOf(op).?;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const o = arithOperands(f.shape, st, regs, instr);
                if (o.bothNumber()) {
                    regs.setFloat(instr.a, fmath.powRuntime(o.lhsFloat(), o.rhsFloat()));
                } else {
                    if (!(vm.arithGeneric(.pow, regs, instr.a, o) catch |e| return parkErr(st, e))) return enterMetaFrame(mode, st, vm);
                }
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// The `arith.* → arithMeta` path on its own: `opModIdivSlow`'s last
    /// resort.
    fn opArithMeta(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const f = comptime bytecode.arithFormOf(op).?;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                if (!(vm.arithGeneric(f.base, regs, instr.a, arithOperands(f.shape, st, regs, instr)) catch |e| return parkErr(st, e))) return enterMetaFrame(mode, st, vm);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// `%` and `//` on two ints, on the raw lanes, with `arith.mod`'s and
    /// `arith.floorDiv`'s exact `-1` cases (`minInt // -1` wraps to
    /// `minInt`; neither reaches the trapping `idiv`). A zero divisor (which
    /// raises), floats and everything else leave for `opModIdivSlow`. The
    /// float lane lives there because its kernel call cost the int lane
    /// 8 instructions when it sat here.
    fn opModIdiv(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const f = comptime bytecode.arithFormOf(op).?;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const o = arithOperands(f.shape, st, regs, instr);
                if (o.bothInt()) {
                    const x: i64 = @bitCast(o.lb());
                    const y: i64 = @bitCast(o.rb());
                    if (y != 0) {
                        regs.setInt(instr.a, switch (f.base) {
                            .mod => if (y == -1) 0 else @mod(x, y),
                            .idiv => if (y == -1) 0 -% x else @divFloor(x, y),
                            else => comptime unreachable,
                        });
                        return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
                    }
                }
                return slowTail(mode, st, pc, instr, vm, tags, payloads);
            }
        }.h;
    }

    /// `opModIdiv`'s slow half: two numbers that are not both ints (so the
    /// result is a float) through the same `fmath` kernels `arith.mod`/
    /// `arith.floorDiv` use, everything else through `opArithMeta` (the
    /// zero-divisor error, `__mod`/`__idiv`).
    fn opModIdivSlow(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const f = comptime bytecode.arithFormOf(op).?;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const o = arithOperands(f.shape, st, regs, instr);
                if (o.bothNumber() and !o.bothInt()) {
                    const x = o.lhsFloat();
                    const y = o.rhsFloat();
                    regs.setFloat(instr.a, switch (f.base) {
                        .mod => fmath.fmodRuntime(x, y),
                        .idiv => fmath.floordivRuntime(x, y),
                        else => comptime unreachable,
                    });
                    return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
                }
                return @call(.always_tail, opArithMeta(mode, op), .{ st, pc, instr, vm, tags, payloads });
            }
        }.h;
    }

    // ---- bitwise ---- (both-int fast lane; else `opArithMeta`)
    fn opBinBit(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const f = comptime bytecode.arithFormOf(op).?;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const o = arithOperands(f.shape, st, regs, instr);
                if (o.bothInt()) {
                    const x: i64 = @bitCast(o.lb());
                    const y: i64 = @bitCast(o.rb());
                    regs.setInt(instr.a, switch (f.base) {
                        .band => x & y,
                        .bor => x | y,
                        .bxor => x ^ y,
                        .shl => arith.shiftLeft(x, y),
                        .shr => arith.shiftRight(x, y),
                        .sar => arith.shiftRightArith(x, y),
                        else => comptime unreachable,
                    });
                } else {
                    return slowTail(mode, st, pc, instr, vm, tags, payloads);
                }
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    // ---- unary ----
    fn opNeg(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const a: usize = instr.a;
                switch (regs.tagAt(instr.b)) {
                    .int => regs.setInt(a, 0 -% @as(i64, @bitCast(regs.bitsAt(instr.b)))),
                    .float => {
                        @setFloatMode(.strict);
                        regs.setFloat(a, -@as(f64, @bitCast(regs.bitsAt(instr.b))));
                    },
                    else => return slowTail(mode, st, pc, instr, vm, tags, payloads),
                }
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// `opNeg`'s and `opBnot`'s slow half: `arith` with the unary
    /// metamethod.
    fn opUnArithSlow(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const v = regs.get(instr.b);
                const r = switch (op) {
                    .neg => vm.unArithMeta(arith.neg(v), vm.mm.unm, v),
                    .bnot => vm.unArithMeta(arith.bnot(v), vm.mm.bnot, v),
                    else => comptime unreachable,
                };
                regs.set(instr.a, (r catch |e| return parkErr(st, e)) orelse return enterMetaFrame(mode, st, vm));
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opNot(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                regs.setBool(instr.a, !regs.get(instr.b).isTruthy());
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opBnot(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                if (regs.tagAt(instr.b) != .int) return slowTail(mode, st, pc, instr, vm, tags, payloads);
                regs.setInt(instr.a, ~@as(i64, @bitCast(regs.bitsAt(instr.b))));
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// `#t` honours `__len` for tables; strings/raw-length fall through.
    fn opLen(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                // Inline string fast path: `#s` is a cached-field read
                // (`cp_len`, S-B) and strings can't carry `__len`, so the
                // outlined `lenValue` call — whose error-union struct return
                // alone measured ~86 cycles/op via a store-forward stall
                // (str_gmatch profile, 2026-08-29: 20% of the bench) — is pure
                // overhead here. Tables (metamethod dispatch), row views, and
                // error cases keep the slow path.
                // A table with no metatable whose border is `Table.length`'s
                // inline fast case is read here too. Everything else is
                // `opLenSlow`, through `slowTail`, so this one makes no call
                // at all.
                const v = regs.get(instr.b);
                if (!v.isHeap()) return slowTail(mode, st, pc, instr, vm, tags, payloads);
                switch (v.heapType()) {
                    .string => regs.setInt(instr.a, @intCast(string.String.fromHeader(v.asHeap()).cpLen())),
                    .table => {
                        const t = table.Table.fromHeader(v.asHeap());
                        if (t.metatable != null) return slowTail(mode, st, pc, instr, vm, tags, payloads);
                        regs.setInt(instr.a, t.lengthFast() orelse return slowTail(mode, st, pc, instr, vm, tags, payloads));
                    },
                    else => return slowTail(mode, st, pc, instr, vm, tags, payloads),
                }
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// `opLen` past its fast cases. A table with no metatable cannot have
    /// `__len`, and `opLen` has already tried `Table.length`'s fast case, so
    /// its border comes straight from `lengthSearch` (an `i64` in a
    /// register); everything else takes `lenValue`'s `__len` probe.
    fn opLenSlow(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const v = regs.get(instr.b);
                if (v.isHeap() and v.heapType() == .table and table.Table.fromHeader(v.asHeap()).metatable == null) {
                    regs.setInt(instr.a, table.Table.fromHeader(v.asHeap()).lengthSearch());
                } else {
                    regs.set(instr.a, (vm.lenValue(v) catch |e| return parkErr(st, e)) orelse return enterMetaFrame(mode, st, vm));
                }
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    // ---- concat ---- `__concat` on `TypeError` (a non-concatable operand);
    // the located fault is preserved when neither has one.
    fn opConcat(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const self = vm;
                const lhs = regs.get(instr.b);
                const rhs = regs.get(instr.c);
                regs.set(instr.a, self.concat(lhs, rhs) catch |e| switch (e) {
                    Error.TypeError => (self.binMeta(self.mm.concat, lhs, rhs, Error.TypeError) catch |e2| return parkErr(st, e2)) orelse return enterMetaFrame(mode, st, vm),
                    else => return parkErr(st, e),
                });
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    // ---- string interpolation (doc 82 §5) ----

    /// `tostr a`: `R[a]` becomes its string form, in place. A `__tostring`
    /// Lua handler gets a continuation frame, finished by `finishOp`.
    fn opTostr(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const v = regs.get(instr.a);
                if (!(v.isHeap() and v.heapType() == .string)) {
                    const r = vm.tostrValue(v) catch |e| return parkErr(st, e);
                    regs.set(instr.a, r orelse return enterMetaFrame(mode, st, vm));
                }
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// `interp a, b, c`: `R[a] = R[b] .. … .. R[b+c-1]`, every operand a string.
    fn opInterp(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                regs.set(instr.a, vm.interpJoin(regs, instr.b, instr.c) catch |e| return parkErr(st, e));
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    // ---- comparisons → boolean register ----
    // `eq`/`ne` decide two same-tag primitives, or two heap values that are
    // the same object or not both tables, on the raw lanes (`Value.eql`:
    // strings are interned, so identity is equality). Mixed numbers, two
    // distinct tables (`__eq`) and row views leave for `opEqNeSlow`.
    fn opEqNe(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const l = eqLanes(regs, instr.b, instr.c);
                if (l == .slow) return slowTail(mode, st, pc, instr, vm, tags, payloads);
                const eqv = l == .yes;
                regs.setBool(instr.a, if (op == .eq) eqv else !eqv);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opEqNeSlow(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const eqv = (vm.valuesEqual(regs.get(instr.b), regs.get(instr.c)) catch |e| return parkErr(st, e)) orelse return enterMetaFrame(mode, st, vm);
                regs.setBool(instr.a, if (op == .eq) eqv else !eqv);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    // Doc 66 P5: equality against a constant (LuaJIT `ISEQP`/`ISEQS`/
    // `ISEQN`). A constant is never a table, so `__eq` cannot fire and each
    // handler decides every operand on its own, with no slow half; each is
    // exactly `Value.eql` against the constant.

    /// `eq_p`/`ne_p`: nil by its tag, a boolean by tag and truth (`asBool`).
    fn opEqP(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const negate = comptime bytecode.eqFormOf(op).?.negate;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const eqv = eqPrimLane(regs, instr.b, instr.c);
                regs.setBool(instr.a, eqv != negate);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// `eq_s`/`ne_s`: strings are interned, so a string equals the constant
    /// exactly when it is the same object.
    fn opEqS(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const negate = comptime bytecode.eqFormOf(op).?.negate;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const eqv = eqStrLane(regs, instr.b, &st.proto.constants[instr.c]);
                regs.setBool(instr.a, eqv != negate);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// `eq_n`/`ne_n`: the same number type on the raw lanes (a float
    /// compares as IEEE, so NaN is unequal and `-0.0 == 0.0`), anything but
    /// a number unequal; the other number type leaves for `opEqNSlow`, so the
    /// common lanes keep a frame with no callee-saved registers.
    fn opEqN(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const negate = comptime bytecode.eqFormOf(op).?.negate;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const l = eqNumLane(regs, instr.b, &st.proto.constants[instr.c]);
                if (l == .slow) return slowTail(mode, st, pc, instr, vm, tags, payloads);
                regs.setBool(instr.a, (l == .yes) != negate);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// `opEqN`'s slow half: an int against a float constant or a float
    /// against an int one, compared exactly (`compareNumeric`, `1 == 1.0`).
    fn opEqNSlow(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const negate = comptime bytecode.eqFormOf(op).?.negate;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const eqv = value.compareNumeric(regs.get(instr.b), st.proto.constants[instr.c]) == .eq;
                regs.setBool(instr.a, eqv != negate);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    // `gt`/`ge` reuse `lt`/`le` with operands swapped (a>b ≡ b<a). Two ints
    // or two floats compare on the raw lanes (`value.compareNumeric` is
    // exactly IEEE order there); a mixed pair, strings and `__lt`/`__le`
    // leave for `opCompareSlow`.
    fn opCompare(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const o = arithOperands(.rr, st, regs, instr);
                const l = orderLanes(op == .lt or op == .gt, if (op == .gt or op == .ge) o.swapped() else o);
                if (l == .slow) return slowTail(mode, st, pc, instr, vm, tags, payloads);
                regs.setBool(instr.a, l == .yes);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opCompareSlow(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const self = vm;
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const raw = switch (op) {
                    .lt => self.compareMeta(.lt, regs.get(instr.b), regs.get(instr.c)),
                    .le => self.compareMeta(.le, regs.get(instr.b), regs.get(instr.c)),
                    .gt => self.compareMeta(.lt, regs.get(instr.c), regs.get(instr.b)),
                    .ge => self.compareMeta(.le, regs.get(instr.c), regs.get(instr.b)),
                    else => unreachable,
                };
                regs.setBool(instr.a, (raw catch |e| return parkErr(st, e)) orelse return enterMetaFrame(mode, st, vm));
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    // Doc 66 P4/P5: the raw lanes of `==` and of the order relations, one
    // definition for the value forms and the compare-and-branch forms.

    /// A lane's verdict: decided, or the operands need the op's slow half.
    /// An enum, not a `?bool`: LLVM keeps it in a register, where an
    /// optional result went through the stack and cost the value forms 3–5
    /// instructions.
    const Lane = enum(u8) {
        no = 0,
        yes = 1,
        slow = 2,

        inline fn of(b: bool) Lane {
            return @fromBackingInt(@intCast(@intFromBool(b)));
        }
    };

    /// `R[b] == R[c]` when both have the same type, and unequal across
    /// types other than two numbers; slow for an int against a float, two
    /// distinct tables (`__eq`) and a row view.
    inline fn eqLanes(regs: RegWindow, b: u16, c: u16) Lane {
        const tb = regs.tagAt(b);
        const tc = regs.tagAt(c);
        const pb = regs.bitsAt(b);
        const pc_ = regs.bitsAt(c);
        if (tb == tc) return switch (tb) {
            .int => Lane.of(pb == pc_),
            .float => blk: {
                @setFloatMode(.strict);
                break :blk Lane.of(@as(f64, @bitCast(pb)) == @as(f64, @bitCast(pc_)));
            },
            .nil => .yes,
            .boolean => Lane.of((pb != 0) == (pc_ != 0)),
            .heap_ref => blk: {
                // Through the payload union, not `@ptrFromInt`: a
                // pointer is narrower than the 64-bit word on wasm32.
                const x = (Value{ .tag = .heap_ref, .payload = .{ .bits = pb } }).asHeap();
                const y = (Value{ .tag = .heap_ref, .payload = .{ .bits = pc_ } }).asHeap();
                if (x.id == y.id) break :blk .yes;
                if (x.type == .table and y.type == .table) break :blk .slow;
                break :blk .no;
            },
            .row_view => .slow,
        };
        if ((tb == .int or tb == .float) and (tc == .int or tc == .float)) return .slow;
        return .no;
    }

    /// `R[b]` against the `Prim` immediate `c`: nil by its tag, a boolean by
    /// tag and truth (`asBool`).
    inline fn eqPrimLane(regs: RegWindow, b: u16, c: u16) bool {
        const t = regs.tagAt(b);
        return switch (@as(bytecode.Prim, @fromBackingInt(@intCast(c)))) {
            .nil => t == .nil,
            .false => t == .boolean and regs.bitsAt(b) == 0,
            .true => t == .boolean and regs.bitsAt(b) != 0,
        };
    }

    /// `R[b]` against an interned string constant: strings are interned, so
    /// a string equals it exactly when it is the same object.
    inline fn eqStrLane(regs: RegWindow, b: u16, k: *const Value) bool {
        // Through the payload union, not `@ptrFromInt`: a pointer is
        // narrower than the 64-bit word on wasm32.
        return regs.tagAt(b) == .heap_ref and
            (Value{ .tag = .heap_ref, .payload = .{ .bits = regs.bitsAt(b) } }).asHeap() == k.asHeap();
    }

    /// `R[b]` against a number constant: the same number type on the raw
    /// lanes (a float compares as IEEE, so NaN is unequal and
    /// `-0.0 == 0.0`), anything but a number unequal; slow for the other
    /// number type.
    inline fn eqNumLane(regs: RegWindow, b: u16, k: *const Value) Lane {
        const t = regs.tagAt(b);
        if (t == k.tag) {
            if (t == .int) return Lane.of(regs.bitsAt(b) == k.payload.bits);
            @setFloatMode(.strict);
            return Lane.of(@as(f64, @bitCast(regs.bitsAt(b))) == @as(f64, @bitCast(k.payload.bits)));
        }
        if (t == .int or t == .float) return .slow;
        return .no;
    }

    /// `lhs < rhs` (`strict`) or `lhs <= rhs` over two ints or two floats
    /// (`value.compareNumeric` is exactly IEEE order there); slow for a
    /// mixed pair, strings and `__lt`/`__le`.
    inline fn orderLanes(comptime strict: bool, o: ArithOperands) Lane {
        if (o.bothInt()) {
            const p: i64 = @bitCast(o.lb());
            const q: i64 = @bitCast(o.rb());
            return Lane.of(if (strict) p < q else p <= q);
        }
        if (o.bothFloat()) {
            @setFloatMode(.strict);
            const p: f64 = @bitCast(o.lb());
            const q: f64 = @bitCast(o.rb());
            return Lane.of(if (strict) p < q else p <= q);
        }
        return .slow;
    }

    // ---- compare-and-branch (doc 66 P4) ----
    // Each is its value form's lanes followed by a jump instead of a
    // register write: `holds` against the polarity in `a`. The slow halves
    // run the full relation, metamethods included.

    /// Jump when the comparison's outcome is the instruction's polarity.
    inline fn cmpBranchTail(comptime mode: ExecMode, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, holds: bool) HandlerResult {
        const npc = if (holds == (instr.a & bytecode.cmp_on_true != 0)) applyJump(pc, instr.aux) else pc;
        return dispatchTail(mode, st, npc, vm);
    }

    /// An ordered compare-and-branch's operands in relation order: `R[b]`
    /// and `R[c]` or `K[c]`, swapped for `>`/`>=`.
    inline fn orderOperands(comptime f: bytecode.CmpForm, st: *const ExecState, regs: RegWindow, instr: *const Instr) ArithOperands {
        const o = arithOperands(if (f.rhs == .reg) .rr else .rk, st, regs, instr);
        return if (f.rel == .gt or f.rel == .ge) o.swapped() else o;
    }

    fn opJOrder(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const f = comptime bytecode.cmpBranchOf(op).?;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const l = orderLanes(f.rel == .lt or f.rel == .gt, orderOperands(f, st, regs, instr));
                if (l == .slow) return slowTail(mode, st, pc, instr, vm, tags, payloads);
                return cmpBranchTail(mode, st, pc, instr, vm, l == .yes);
            }
        }.h;
    }

    fn opJOrderSlow(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const f = comptime bytecode.cmpBranchOf(op).?;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const o = orderOperands(f, st, regs, instr);
                const raw = if (f.rel == .lt or f.rel == .gt)
                    vm.compareMeta(.lt, o.lhs(), o.rhs())
                else
                    vm.compareMeta(.le, o.lhs(), o.rhs());
                return cmpBranchTail(mode, st, pc, instr, vm, (raw catch |e| return parkErr(st, e)) orelse return enterMetaFrame(mode, st, vm));
            }
        }.h;
    }

    fn opJEq(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const f = comptime bytecode.cmpBranchOf(op).?;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const l: Lane = switch (f.rhs) {
                    .reg => eqLanes(regs, instr.b, instr.c),
                    .prim => Lane.of(eqPrimLane(regs, instr.b, instr.c)),
                    .str => Lane.of(eqStrLane(regs, instr.b, &st.proto.constants[instr.c])),
                    .num => eqNumLane(regs, instr.b, &st.proto.constants[instr.c]),
                };
                if (l == .slow) return slowTail(mode, st, pc, instr, vm, tags, payloads);
                return cmpBranchTail(mode, st, pc, instr, vm, l == .yes);
            }
        }.h;
    }

    /// `jeq`'s and `jeq_n`'s slow halves: `__eq` for two tables, and an
    /// int against a float compared exactly (`1 == 1.0`).
    fn opJEqSlow(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        const f = comptime bytecode.cmpBranchOf(op).?;
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const holds = switch (f.rhs) {
                    .reg => (vm.valuesEqual(regs.get(instr.b), regs.get(instr.c)) catch |e| return parkErr(st, e)) orelse return enterMetaFrame(mode, st, vm),
                    .num => value.compareNumeric(regs.get(instr.b), st.proto.constants[instr.c]) == .eq,
                    .prim, .str => comptime unreachable,
                };
                return cmpBranchTail(mode, st, pc, instr, vm, holds);
            }
        }.h;
    }

    // ---- control flow ----
    // Jumps stay threaded for the *forward* (and not-taken) case — the tail
    // dispatch re-enters the next instruction directly. Only a real loop
    // back-edge (`npc <= cur_pc` while tracing is enabled — exactly the
    // epilogue's guard) musttails into `backEdgeHandler`; when tracing is off
    // the epilogue is inert, so a back-edge threads too. `cur_pc` is this
    // jump's own pc (`pc - 1`), so the test sees the post-jump target.
    fn opJump(comptime mode: ExecMode, comptime op: bytecode.OpCode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                var npc = pc;
                switch (op) {
                    .jmp => npc = applyJump(pc, instr.aux),
                    .jmp_if_false => {
                        if (!regs.get(instr.a).isTruthy()) npc = applyJump(pc, instr.aux);
                    },
                    .jmp_if_true => {
                        if (regs.get(instr.a).isTruthy()) npc = applyJump(pc, instr.aux);
                    },
                    .jmp_if_not_nil => {
                        if (!regs.get(instr.a).isNil()) npc = applyJump(pc, instr.aux);
                    },
                    else => unreachable,
                }
                // Doc 58 §4.2: no jump is a back-edge any more. The only
                // backward jumps the compiler emits are the two loop closers
                // (`while`'s `jmp` to its condition, `repeat`'s condition
                // branch to its marker) and the earlier links of a `repeat`
                // test onto the same marker (doc 66), and the marker is the
                // back-edge that counts the iteration. `for_loop`/`tfor_loop` keep their own.
                return dispatchTail(mode, st, npc, vm);
            }
        }.h;
    }

    // ---- numeric for ----
    // R[a..a+3) = (init, limit, step), as Lua 5.4's `forprep`: validate them,
    // raise on a zero step, and test the first index (`arith.forFirstIndex`,
    // a float unless init and step are both ints) against the limit. If the
    // loop runs, publish it to R[a] and the loop variable R[a+3] and enter the
    // body at `pc`; else jump past the `for_loop` (`aux` targets the
    // `for_loop`). No pre-subtracted index: `init - step` can wrap, which made
    // a real overflow in `for_loop` indistinguishable from the first add
    // undoing it, and is inexact for floats. Entering the body takes the
    // back-edge path the first `for_loop` used to: the header's hot count,
    // trip gate and trace entry see the first iteration, as before — through
    // the patched entry when the `for_loop` is patched (`patchedForEntry`).
    fn opForPrep(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const a: usize = instr.a;
                const limit = regs.get(a + 1);
                const step = regs.get(a + 2);
                if (!regs.get(a).isNumber() or !limit.isNumber() or !step.isNumber()) {
                    return parkErr(st, Error.TypeError);
                }
                if (arith.forStepIsZero(step)) return parkErr(st, Error.ForStepZero);
                const first = arith.forFirstIndex(regs.get(a), step);
                if (!arith.forWithin(first, limit, step))
                    return dispatchTail(mode, st, applyJump(pc, instr.aux) + 1, vm);
                regs.set(a, first);
                regs.set(a + 3, first);
                if (!vm.trace.config.enabled) return dispatchTail(mode, st, pc, vm);
                const fl = &st.code[applyJump(pc, instr.aux)];
                if (fl.op == .jfor_loop) {
                    const slot: u16 = fl.b;
                    const patch = vm.trace.registry.entry_registry.entry_patches.items[slot];
                    const enter = patch.live and !vm.jitSuspended(mode);
                    if (enter) vm.trace.for_prep_patched +|= 1;
                    return patchedForEntry(mode, st, pc, instr, patch, slot, enter, vm, tags, payloads);
                }
                return @call(.always_tail, gatedBackEdgeHandler(mode), .{ st, pc, instr, vm, tags, payloads });
            }
        }.h;
    }

    // idx += step; if still within limit (direction by step sign) and the int
    // add didn't overflow, publish idx to the loop var R[a+3] and take the
    // back-edge. An all-int or all-float (index, limit, step) steps here, on
    // the raw lanes; every other shape is `opForLoopSlow`, through
    // `slowTail`.
    fn opForLoop(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const within = forLoopLanes(regs, instr.a) orelse
                    return slowTail(mode, st, pc, instr, vm, tags, payloads);
                return forLoopNext(mode, st, pc, instr, vm, tags, payloads, within);
            }
        }.h;
    }

    /// `opForLoop`'s other shapes, through the whole `forLoopStep`.
    fn opForLoopSlow(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const within = forLoopStep(regs, instr.a) catch |e| return parkErr(st, e);
                return forLoopNext(mode, st, pc, instr, vm, tags, payloads, within);
            }
        }.h;
    }

    /// The rest of a `for_loop` once the step has run: publish the index and
    /// take the back-edge if still `within`, else fall out of the loop.
    inline fn forLoopNext(comptime mode: ExecMode, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64, within: bool) HandlerResult {
        const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
        const a: usize = instr.a;
        const cur_pc = pc - 1;
        var npc = pc;
        if (within) {
            regs.copy(a + 3, a);
            npc = applyJump(pc, instr.aux);
        }
        if (vm.trace.config.enabled and npc <= cur_pc)
            return @call(.always_tail, gatedBackEdgeHandler(mode), .{ st, npc, instr, vm, tags, payloads });
        return dispatchTail(mode, st, npc, vm);
    }

    // Doc 20 Phase 1 (patched trace entry, the BC_JFORL analogue): only ever
    // fetched from a per-VM copy-on-patch code image over a qualified
    // `.for_loop`; canonical `Proto.code` never contains it. §R2-3 discipline:
    // the shared `for_loop` step runs EXACTLY once, and every non-entered
    // back-edge reaches the ordinary epilogue presenting the canonical
    // instruction (`patch.orig`, §R2-5) — no shortcut, no rewind/refetch.
    fn opJForLoop(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr_in: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const self = vm;
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const cur_pc = pc - 1;
                const slot: u16 = instr_in.b;
                const patch = self.trace.registry.entry_registry.entry_patches.items[slot];
                const live = patch.live;
                // Doc 63 §5.9: a suspended handler neither recovers nor enters;
                // it runs the step and takes the virgin path below, whose
                // epilogue is gated too. `patch.orig` stays readable: nothing
                // drains while suspended.
                const suspended = self.jitSuspended(mode);
                if (!live and !suspended) {
                    // §R6-1 pre-step recovery — a LEGITIMATE deferred-unpatch
                    // state, not a defensive-unreachable one (codex
                    // post-landing review of 7fa7e1a): marks can originate
                    // outside any drained grammar — recorder aborts
                    // (`gateAnchor(rec.anchor)`) fire mid-dispatch where
                    // draining would install under a frame that cannot
                    // re-resolve its image pointer, and the walk's
                    // post-epilogue retire/miss/gate sites mark after their
                    // turn's drain. This arm is the sole slot-pointer holder
                    // and sits outside any receipt grammar, so the complete
                    // synchronous unpatch transaction is safe here; then
                    // continue as the virgin `.for_loop` arm (musttail into
                    // the epilogue after the step). `patch.orig` stays
                    // readable through the tombstone: reuse only happens in a
                    // drain's install pass, and none runs between here and the
                    // step.
                    self.trace.unpatchSlot(slot);
                }
                // §R2-5: everything downstream — the epilogue's
                // `instr.op == .for_loop` reads, the recorder mirror — sees
                // the canonical instruction. Same `a`/`aux` operands by
                // construction (install preserves them).
                // Pointer, not a local copy: the musttail chain outlives this
                // handler's frame, so anything passed onward must be
                // frame-independent — `patch.orig` is slot-stable (reuse only
                // happens in a drain's install pass; the epilogue copies what
                // it needs before its drains run).
                const instr = &patch.orig;
                const a: usize = instr.a;
                // The shared numeric-`for` step, exactly once — INCLUDING the
                // internal-index increment, the `.for_loop` arm's first line
                // (omitting it re-takes the back-edge with a stale index: the
                // §R2-3 hazard, caught as +strikes×n guest corruption in the
                // T3 e2e test). `forLoopStep` does the increment.
                const within = forLoopStep(regs, a) catch |e| return parkErr(st, e);
                var npc = pc;
                if (within) {
                    regs.copy(a + 3, a);
                    npc = applyJump(pc, instr.aux);
                }
                // Loop exit → thread exactly as `.for_loop` (the back-edge
                // machinery is never visited — `npc <= cur_pc` is false). A
                // patch exists ⇒ tracing is enabled, so the plain comparison
                // is the same predicate `.for_loop` uses.
                if (!(npc <= cur_pc)) {
                    return dispatchTail(mode, st, npc, vm);
                }
                // Defensive-unpatched: virgin cascade (cold path IS the
                // existing cascade, reached by unpatching BEFORE the step ran
                // above — §R2-3's double-increment hazard avoided). Also the
                // suspended path (doc 63 §5.9).
                return patchedForEntry(mode, st, npc, instr, patch, slot, live and !suspended, vm, tags, payloads);
            }
        }.h;
    }

    /// The patched numeric-`for` entry (doc 20) at the loop header `npc`,
    /// with the iteration's index already published. Shared by `.jfor_loop`
    /// after its step and by a `for_prep` entering the body of a loop whose
    /// `for_loop` is patched: LuaJIT patches FORI to JFORI alongside JFORL
    /// (`lj_trace.c` `trace_stop`), so a loop's first trip enters its trace
    /// the way every later trip does. Through the discovery walk instead, a
    /// first-trip zero-progress exit left a hot side want to the next
    /// `onBackEdge`, one iteration late — recording the parent's own shape
    /// again as a duplicate sibling (euler14-bit). `instr` is the canonical
    /// instruction a bypass presents (`patch.orig`, or the `for_prep`);
    /// `enter` is false when the slot is dead or the JIT suspended.
    inline fn patchedForEntry(
        comptime mode: ExecMode,
        st: *ExecState,
        npc: usize,
        instr: *const Instr,
        patch: *trace.EntryPatch,
        slot: u16,
        enter: bool,
        vm: *Vm,
        tags: [*]u8,
        payloads: [*]u64,
    ) HandlerResult {
        const self = vm;
        const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
        if (!enter) return @call(.always_tail, backEdgeHandler(mode), .{ st, npc, instr, vm, tags, payloads });
        // The loop lane, the walk's entry, or the §R1-5 bypass.
        const directive = self.enterLoopPatch(mode, patch, slot, st.closure, st.proto, regs, st.base, npc) orelse
            return @call(.always_tail, backEdgeHandler(mode), .{ st, npc, instr, vm, tags, payloads });
        self.refreshCodeAfter(st, &directive);
        switch (directive) {
            .next_candidate => {
                // Fall through to the tier-0 body. Mirror the walk's
                // T3 invariant: a recording must never run under
                // `.fast` (its prologue elides the mirror).
                if (mode == .fast and self.trace.isRecording()) {
                    st.frame.pc = npc;
                    return .switch_mode;
                }
                return dispatchTail(mode, st, npc, vm);
            },
            .resume_tier0 => |rpc| return resumeTier0(mode, st, rpc, vm),
            .switch_mode_at => |rpc| {
                st.frame.pc = rpc;
                return .switch_mode;
            },
            // Doc 87: glue link moved frames from a loop-anchor entry.
            .resume_frame_motion => |rpc| {
                reloadTopFrame(st);
                if (mode == .fast and !vm.runFastPath()) {
                    st.frame.pc = rpc;
                    return .switch_mode;
                }
                return dispatchTail(mode, st, rpc, vm);
            },
            // Doc 77 §8: only one-shot recordings close at a return.
            .resume_closed_ret, .resume_frame_motion_closed_ret, .raise_frame_motion_at => @panic("return/frame-motion terminal from a loop-anchor entry"),
            // Doc 45 D5: park the precise effect error at its
            // bytecode — registers already snapshot-restored.
            .raise_at => |r| {
                st.frame.pc = r.pc;
                return parkErr(st, r.err);
            },
            .enter_loop_at => |e| return enterLoopAt(mode, st, e, vm),
        }
    }

    // Doc 20 Phase 3: patched entry for the loop-closing jumps the compiler
    // actually emits — `.jmp` for `while`, and `.jmp_if_false` for `repeat`.
    // The slot's canonical `orig` selects the exact jump semantics; only a
    // taken back-edge may enter native. All bypasses present `orig` to the
    // ordinary back-edge epilogue, exactly like `.jfor_loop`.
    fn opJLoop(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr_in: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const self = vm;
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const slot: u16 = instr_in.b;
                const patch = self.trace.registry.entry_registry.entry_patches.items[slot];
                const live = patch.live;
                // Doc 63 §5.9: as the numeric-for arm.
                const suspended = self.jitSuspended(mode);
                if (!live and !suspended) {
                    // Same deferred-unpatch recovery as the numeric-for arm:
                    // complete the transaction before executing the canonical
                    // instruction once.
                    self.trace.unpatchSlot(slot);
                }
                // Pointer, not a local copy: the musttail chain outlives this
                // handler's frame, so anything passed onward must be
                // frame-independent — `patch.orig` is slot-stable (reuse only
                // happens in a drain's install pass; the epilogue copies what
                // it needs before its drains run).
                const instr = &patch.orig;
                const a: usize = instr.a;
                var npc = pc;
                // Doc 58 §4.2: `took` replaces the old `npc <= cur_pc` test.
                // A `loop` marker's header is FORWARD (`pc`, the body start),
                // so the back-edge cannot be recognised by direction any more.
                var took = false;
                switch (instr.op) {
                    // Doc 58: the loop marker always takes its back-edge —
                    // reaching it means the `while`/`repeat` condition already
                    // said "run the body". Execution falls through to `pc`,
                    // which is the header.
                    .loop => took = true,
                    // Generic-for test+continue (doc 30 c5): first loop var
                    // non-nil → publish it as ctrl and take the back-edge;
                    // nil → fall through (loop done). Byte-identical to the
                    // canonical `.tfor_loop` arm.
                    .tfor_loop => if (!regs.get(a + 3).isNil()) {
                        regs.set(a + 2, regs.get(a + 3));
                        npc = applyJump(pc, instr.aux);
                        took = true;
                    },
                    else => unreachable, // install accepts only loop back-edges
                }
                // A generic-for whose control var went nil leaves the loop.
                if (!took) {
                    return dispatchTail(mode, st, npc, vm);
                }
                if (!live or suspended) return @call(.always_tail, backEdgeHandler(mode), .{ st, npc, instr, vm, tags, payloads }); // restored virgin cascade
                const directive = self.enterLoopPatch(mode, patch, slot, st.closure, st.proto, regs, st.base, npc) orelse
                    return @call(.always_tail, backEdgeHandler(mode), .{ st, npc, instr, vm, tags, payloads });
                self.refreshCodeAfter(st, &directive);
                switch (directive) {
                    .next_candidate => {
                        if (mode == .fast and self.trace.isRecording()) {
                            st.frame.pc = npc;
                            return .switch_mode;
                        }
                        return dispatchTail(mode, st, npc, vm);
                    },
                    .resume_tier0 => |rpc| return resumeTier0(mode, st, rpc, vm),
                    .switch_mode_at => |rpc| {
                        st.frame.pc = rpc;
                        return .switch_mode;
                    },
                    // Doc 87: glue link moved frames from a loop-anchor entry.
                    .resume_frame_motion => |rpc| {
                        reloadTopFrame(st);
                        if (mode == .fast and !vm.runFastPath()) {
                            st.frame.pc = rpc;
                            return .switch_mode;
                        }
                        return dispatchTail(mode, st, rpc, vm);
                    },
                    // Doc 77 §8: only one-shot recordings close at a return.
                    .resume_closed_ret, .resume_frame_motion_closed_ret, .raise_frame_motion_at => @panic("return/frame-motion terminal from a loop-anchor entry"),
                    // Doc 45 D5: park the precise effect error at its
                    // bytecode — registers already snapshot-restored.
                    .raise_at => |r| {
                        st.frame.pc = r.pc;
                        return parkErr(st, r.err);
                    },
                    .enter_loop_at => |e| return enterLoopAt(mode, st, e, vm),
                }
            }
        }.h;
    }

    // Doc 44 P0: patched FUNCTION-HEAD trace entry (LuaJIT JFUNCF analogue).
    // Written only into a per-VM image over a head-qualified proto's pc 0.
    // Unlike `.jfor_loop`/`.jloop` the patched-over instruction is ARBITRARY,
    // so this handler owns no canonical step of its own: every decline/bypass
    // tail-dispatches `patch.orig` through the ordinary handler table (the
    // recorder mirror already presents the canonical instruction, §R1-3).
    fn opJFuncHead(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr_in: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const self = vm;
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const cur_pc = pc - 1; // == patch_pc == 0 by construction
                const slot: u16 = instr_in.b;
                const patch = self.trace.registry.entry_registry.entry_patches.items[slot];
                // Every decline/bypass below dispatches `&st.proto.code[cur_pc]`
                // (canonical-identical to `patch.orig` by the install
                // invariant) — NEVER `&patch.orig`: straight-line handlers
                // walk `instrNext(instr)` and a detached struct pointer has
                // no successor instruction behind it. Walking on into
                // `proto.code` is sound (virgin ops, canonical semantics);
                // the next jump/call re-derives from `st.code` and re-sees
                // any patched pcs.
                //
                // Doc 84 §4.2: one gate decides the route (`oneShotGate`).
                const directive = switch (self.oneShotGate(mode, patch, .head)) {
                    .lane => |nt| self.enterOneShotLane(mode, patch, slot, nt, st.closure, st.proto, regs, st.base, cur_pc),
                    // Patched entry: the identical entry/receipt routine the loop
                    // arms use. Guard failures leave regs untouched since entry
                    // (tier-1a/native evaluate into scratch; only φ-writeback and
                    // committed flushes touch the file), so the zero-exit resume
                    // at `cur_pc` re-runs the body on tier-0 from the same state —
                    // the function-entry deopt snapshot IS pc 0's register state.
                    .walk => |quiet_refused| self.enterPatchedTrace(mode, patch, slot, st.closure, st.proto, regs, st.base, cur_pc, quiet_refused),
                    .canonical => return @call(.always_tail, handlerTable(mode)[@backingInt(st.proto.code[cur_pc].op)], .{ st, pc, &st.proto.code[cur_pc], vm, tags, payloads }),
                    .unpatch => {
                        // §R6-1 deferred-unpatch recovery, exactly the loop arms'
                        // discipline: complete the transaction, then run the
                        // canonical instruction.
                        self.trace.unpatchSlot(slot);
                        return @call(.always_tail, handlerTable(mode)[@backingInt(st.proto.code[cur_pc].op)], .{ st, pc, &st.proto.code[cur_pc], vm, tags, payloads });
                    },
                };
                self.refreshCodeAfter(st, &directive);
                switch (directive) {
                    .next_candidate => {
                        // Tier-0 owns the body. T3 invariant: a recording must
                        // never run under `.fast` (its prologue elides the
                        // mirror) — park at pc 0; the `.full` re-entry's
                        // bypass above then routes to the canonical handler.
                        if (mode == .fast and self.trace.isRecording()) {
                            st.frame.pc = cur_pc;
                            return .switch_mode;
                        }
                        return @call(.always_tail, handlerTable(mode)[@backingInt(st.proto.code[cur_pc].op)], .{ st, pc, &st.proto.code[cur_pc], vm, tags, payloads });
                    },
                    // A `.terminal` completion resumes AT the unexecuted
                    // ret/self-call; a guard-fail zero exit resumes at pc 0 —
                    // both are ordinary tier-0 dispatches. pc 0 re-dispatch
                    // cannot loop: a failed entry returns `.next_candidate`
                    // (handled above), never `.resume_tier0(0)`.
                    .resume_tier0 => |rpc| return resumeTier0(mode, st, rpc, vm),
                    .switch_mode_at => |rpc| {
                        st.frame.pc = rpc;
                        return .switch_mode;
                    },
                    // Doc 44 D11: the native run pushed real frames — the top
                    // frame is now the descent's leaf. Reload onto it and
                    // dispatch: `term.aux` re-executes the leaf's refused
                    // self-call generically; pc 0 runs the leaf's own
                    // jfunc_head walk (which owns the failure accounting).
                    .resume_frame_motion => |rpc| {
                        reloadTopFrame(st);
                        // A native pop's resume counted toward a continuation
                        // anchor (`consumeDescentTerminalRow`); `.fast` parks
                        // and flips, as `opRet` does (the frame's `pc` is
                        // already the resume pc).
                        if (mode == .fast and self.trace.pending_ret_anchor != null) return .switch_mode;
                        return dispatchTail(mode, st, rpc, vm);
                    },
                    // Doc 77 §8: the trace ran a `ret_close`'s closes.
                    .resume_closed_ret => |rpc| return resumeClosedRet(mode, st, rpc, vm),
                    .resume_frame_motion_closed_ret => |rpc| {
                        reloadTopFrame(st);
                        return resumeClosedRet(mode, st, rpc, vm);
                    },
                    // Doc 45 D5: park the precise effect error at its
                    // bytecode — registers already snapshot-restored.
                    .raise_at => |r| {
                        st.frame.pc = r.pc;
                        return parkErr(st, r.err);
                    },
                    .raise_frame_motion_at => |r| {
                        reloadTopFrame(st);
                        st.frame.pc = r.pc;
                        return parkErr(st, r.err);
                    },
                    .enter_loop_at => |e| return enterLoopAt(mode, st, e, vm),
                }
            }
        }.h;
    }

    // Doc 44 D12b: patched CONTINUATION trace entry (the return-side
    // `jfunc_head` twin). Written only into a per-VM image over a hot
    // post-call resume pc. Like `.jfunc_head` the patched-over instruction is
    // ARBITRARY, so every decline/bypass tail-dispatches the canonical
    // instruction through the ordinary handler table. Entered from `opRet`'s
    // dispatchTail — and from straight-line flow into the same pc, which is
    // free extra coverage (the trace guards its own entry types).
    fn opJCont(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr_in: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const self = vm;
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const cur_pc = pc - 1; // == patch_pc == the resume pc
                const slot: u16 = instr_in.b;
                const patch = self.trace.registry.entry_registry.entry_patches.items[slot];
                // Every decline/bypass below dispatches `&st.proto.code[cur_pc]`
                // (canonical-identical to `patch.orig` by the install
                // invariant) — never `&patch.orig` (no successor instruction
                // behind a detached struct pointer; the jfunc_head note).
                //
                // Doc 84 §4.2: one gate decides the route, as jfunc_head.
                const directive = switch (self.oneShotGate(mode, patch, .cont)) {
                    .lane => |nt| self.enterOneShotLane(mode, patch, slot, nt, st.closure, st.proto, regs, st.base, cur_pc),
                    // Patched entry: the identical entry/receipt routine. Guard
                    // failures leave regs untouched since entry, so the zero-exit
                    // resume at `cur_pc` re-runs the continuation on tier-0 from
                    // the same state — the entry deopt snapshot IS this pc's
                    // register state.
                    .walk => |quiet_refused| self.enterPatchedTrace(mode, patch, slot, st.closure, st.proto, regs, st.base, cur_pc, quiet_refused),
                    .canonical => return @call(.always_tail, handlerTable(mode)[@backingInt(st.proto.code[cur_pc].op)], .{ st, pc, &st.proto.code[cur_pc], vm, tags, payloads }),
                    .unpatch => {
                        // §R6-1 deferred-unpatch recovery.
                        self.trace.unpatchSlot(slot);
                        return @call(.always_tail, handlerTable(mode)[@backingInt(st.proto.code[cur_pc].op)], .{ st, pc, &st.proto.code[cur_pc], vm, tags, payloads });
                    },
                };
                self.refreshCodeAfter(st, &directive);
                switch (directive) {
                    .next_candidate => {
                        // T3: a recording must never run under `.fast`.
                        if (mode == .fast and self.trace.isRecording()) {
                            st.frame.pc = cur_pc;
                            return .switch_mode;
                        }
                        return @call(.always_tail, handlerTable(mode)[@backingInt(st.proto.code[cur_pc].op)], .{ st, pc, &st.proto.code[cur_pc], vm, tags, payloads });
                    },
                    .resume_tier0 => |rpc| return resumeTier0(mode, st, rpc, vm),
                    .switch_mode_at => |rpc| {
                        st.frame.pc = rpc;
                        return .switch_mode;
                    },
                    // Doc 44 D12c: a continuation can now commit either a
                    // self-call push (unarmed call-head miss) or return pops
                    // before its frame link misses/cap-yields. Reload the
                    // actual top frame and dispatch the explicit final resume
                    // pc exactly as the head-entry motion path does.
                    .resume_frame_motion => |rpc| {
                        reloadTopFrame(st);
                        // A native pop's resume counted toward a continuation
                        // anchor (`consumeDescentTerminalRow`); `.fast` parks
                        // and flips, as `opRet` does (the frame's `pc` is
                        // already the resume pc).
                        if (mode == .fast and self.trace.pending_ret_anchor != null) return .switch_mode;
                        return dispatchTail(mode, st, rpc, vm);
                    },
                    // Doc 77 §8: the trace ran a `ret_close`'s closes.
                    .resume_closed_ret => |rpc| return resumeClosedRet(mode, st, rpc, vm),
                    .resume_frame_motion_closed_ret => |rpc| {
                        reloadTopFrame(st);
                        return resumeClosedRet(mode, st, rpc, vm);
                    },
                    // Doc 45 D5: park the precise effect error at its
                    // bytecode — registers already snapshot-restored.
                    .raise_at => |r| {
                        st.frame.pc = r.pc;
                        return parkErr(st, r.err);
                    },
                    .raise_frame_motion_at => |r| {
                        reloadTopFrame(st);
                        st.frame.pc = r.pc;
                        return parkErr(st, r.err);
                    },
                    .enter_loop_at => |e| return enterLoopAt(mode, st, e, vm),
                }
            }
        }.h;
    }

    // generic-for test: the preceding `call` filled R[a+3..] with the
    // iterator's results. Continue iff the first var is non-nil (Lua stops
    // only on nil; `false` continues), publishing it as the next control
    // R[a+2] and taking the back-edge. Else fall through (exit).
    fn opTForLoop(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const a: usize = instr.a;
                const cur_pc = pc - 1;
                var npc = pc;
                if (!regs.get(a + 3).isNil()) {
                    regs.set(a + 2, regs.get(a + 3));
                    npc = applyJump(pc, instr.aux);
                }
                if (vm.trace.config.enabled and npc <= cur_pc)
                    return @call(.always_tail, gatedBackEdgeHandler(mode), .{ st, npc, instr, vm, tags, payloads });
                return dispatchTail(mode, st, npc, vm);
            }
        }.h;
    }

    /// Is `f` the `next` builtin? `itern`'s fast-lane test (doc 66 P1).
    inline fn isNextNative(f: Value) bool {
        return f.isHeap() and f.heapType() == .native and stdbase.isNext(function.Native.fromHeader(f.asHeap()));
    }

    /// One `next` step's results as the `call a+3, 2, want` it stands for
    /// leaves them: the key, the value when two or more are wanted, then nil
    /// (`key` nil at the end of the traversal, when `next` returns none).
    inline fn writeIternStep(regs: RegWindow, a: usize, want: u16, key: Value, val: Value) void {
        regs.set(a + 3, key);
        if (want >= 2) regs.set(a + 4, val);
        var k: usize = 2;
        while (k < want) : (k += 1) regs.set(a + 3 + k, Value.nil());
    }

    /// Doc 66 P1: the generic-`for` step, `itern a, c`. Its fast lane is
    /// `next` over a plain table, inline and call-free: the `nextStep` scan
    /// of the array part from the control key, and the hash part's usual
    /// step after a live control (`HashPart.isLastReturned`). The first
    /// hash key, a `row_view`, a grid and a float-spelled control leave for
    /// `opIternSlow`; every other iterator for `opIternCall`.
    fn opItern(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const a: usize = instr.a;
                const f = regs.get(a);
                if (!(f.isHeap() and f.heapType() == .native))
                    return coldTail(mode, st, pc, instr, vm, tags, payloads);
                const nat = function.Native.fromHeader(f.asHeap());
                // Another native iterator takes its own lane (`IternLane`),
                // `opIternCall` for most: the call `itern` replaced.
                if (!stdbase.isNext(nat)) return iternLaneTail(mode, nat.itern, st, pc, instr, vm, tags, payloads);
                const s = regs.get(a + 1);
                if (s.isHeap() and s.heapType() == .table) {
                    const t = table.Table.fromHeader(s.asHeap());
                    const ctrl = regs.get(a + 2);
                    // Where `nextStep` resumes in the array part: at its
                    // start, or after an integer key inside it.
                    const resume_at: ?i64 = if (ctrl.isNil())
                        0
                    else if (ctrl.isInt() and array.ArrayPart.inArray(ctrl.asInt(), t.array.asize))
                        ctrl.asInt() + 1
                    else
                        null;
                    if (resume_at) |first| if (!t.array.isGrid()) {
                        const n: i64 = @intCast(t.array.asize);
                        var i = first;
                        while (i < n) : (i += 1) {
                            const v = t.array.get(@intCast(i));
                            if (!v.isNil()) {
                                writeIternStep(regs, a, instr.c, Value.int(i), v);
                                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
                            }
                        }
                        if (t.hash.live == 0) {
                            writeIternStep(regs, a, instr.c, Value.nil(), Value.nil());
                            return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
                        }
                    };
                    // `nextStep`'s hash arm, for a control outside the array
                    // part. A float key is never integral, so `normalizeKey`
                    // leaves a matching one as it is.
                    if (resume_at == null and !t.array.isGrid() and t.hash.isLastReturned(ctrl)) {
                        if (t.hash.liveFrom(t.hash.iter_pos + 1)) |entry|
                            writeIternStep(regs, a, instr.c, entry.key, entry.value_ptr.*)
                        else
                            writeIternStep(regs, a, instr.c, Value.nil(), Value.nil());
                        return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
                    }
                }
                return slowTail(mode, st, pc, instr, vm, tags, payloads);
            }
        }.h;
    }

    /// `next`'s step off the call-free lane: the one `stdbase.iternStep`
    /// takes without allocating, from hash insertion order (its first key, or
    /// after a key other than the one returned last), or a `row_view`. A
    /// grid to deflate or a bad argument leaves for
    /// `opIternCall`.
    fn opIternSlow(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const a: usize = instr.a;
                if (isNextNative(regs.get(a))) {
                    if (stdbase.iternStep(regs.get(a + 1), regs.get(a + 2))) |step| {
                        if (step.found)
                            writeIternStep(regs, a, instr.c, step.key, step.val)
                        else
                            writeIternStep(regs, a, instr.c, Value.nil(), Value.nil());
                        return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
                    }
                }
                // Its own handler (`coldTail`), so the call's register
                // pressure stays off the `next` step above.
                return coldTail(mode, st, pc, instr, vm, tags, payloads);
            }
        }.h;
    }

    /// `ipairs`'s step over a plain table, call-free: `nInextN`'s
    /// `(i+1, t[i+1])`, or none at the first nil, `i+1` wrapping as the
    /// native's does. A grid (which the native deflates), a `row_view`, or a
    /// control that is not an integer is the call `itern` replaced.
    fn opIternInext(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const a: usize = instr.a;
                const s = regs.get(a + 1);
                const ctrl = regs.get(a + 2);
                if (s.isHeap() and s.heapType() == .table and ctrl.isInt()) {
                    const t = table.Table.fromHeader(s.asHeap());
                    if (!t.array.isGrid()) {
                        const j = ctrl.asInt() +% 1;
                        const v = t.getInt(j);
                        if (v.isNil())
                            writeIternStep(regs, a, instr.c, Value.nil(), Value.nil())
                        else
                            writeIternStep(regs, a, instr.c, Value.int(j), v);
                        return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
                    }
                }
                return coldTail(mode, st, pc, instr, vm, tags, payloads);
            }
        }.h;
    }

    /// `itern` as the sequence it replaced, `move a+3,a; move a+4,a+1;
    /// move a+5,a+2` then the `call a+3, 2, c` (`callTail`): another
    /// iterator, or a `next` step the lanes above don't take.
    fn opIternCall(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const a: usize = instr.a;
                regs.set(a + 3, regs.get(a));
                regs.set(a + 4, regs.get(a + 1));
                regs.set(a + 5, regs.get(a + 2));
                return callTail(mode, .itern, st, pc, instr, vm, tags, payloads);
            }
        }.h;
    }

    // ---- tables ----
    fn opNewTable(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                if (instr.c != 0) return coldTail(mode, st, pc, instr, vm, tags, payloads);
                const t = vm.heap.newTable() catch |e| return parkErr(st, e);
                regs.set(instr.a, Value.heap(&t.header));
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// `new_table` with a hash part for `c` keys (doc 72 P0): a cold lane,
    /// so the second allocation path stays out of every `{}`.
    fn opNewTableSized(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const t = vm.heap.newTableSized(instr.c) catch |e| return parkErr(st, e);
                regs.set(instr.a, Value.heap(&t.header));
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opGetIndex(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                // Array fast-path: a table indexed by an in-range integer key
                // reads straight from the typed array part, skipping the
                // `indexGet → Table.get → normalizeKey → getInt` call layering
                // (the ~22% `Table.get` in the nsieve profile). This is a pure
                // shortcut to the exact value `getInt` would return for an
                // in-bounds int key (table.zig:105); every other shape — float
                // key, out-of-range, hash-resident, non-table — falls through
                // to the unchanged helper, so semantics and determinism are
                // identical (no allocation on either branch).
                //
                // Both fast paths call nothing; everything else leaves for
                // `opGetIndexSlow`, so a hit saves no registers.
                const self = vm;
                const container = regs.get(instr.b);
                const key = regs.get(instr.c);
                const hit: ?Value = blk: {
                    if (container.isHeap() and container.heapType() == .table and key.isInt()) {
                        const tbl = table.Table.fromHeader(container.asHeap());
                        const i = key.asInt();
                        // A grid table's `t[i]` is a transient `row_view`, not
                        // a raw slot — skip the fast path and let `indexGet →
                        // Table.getInt` mint the handle. (Phase 3, doc 14.)
                        if (!tbl.array.isGrid()) {
                            if (array.ArrayPart.inArray(i, tbl.array.asize)) {
                                // A *present* (non-nil) in-bounds slot is a raw
                                // read regardless of any metatable — Lua only
                                // consults `__index` for an absent key.
                                const v = tbl.array.get(@intCast(i));
                                if (!v.isNil()) break :blk v;
                            } else if (tbl.hash.liveIntNode(i)) |n| {
                                // Past the array part only the hash part can
                                // hold the key (`Table.getInt`).
                                break :blk n.value;
                            }
                            // Absent (a hole, or past the end: `tree[2]` on a
                            // leaf): nil, unless an `__index` must be asked.
                            if (tbl.metatable == null) break :blk Value.nil();
                        }
                    }
                    // Heap-key fast path (`t.name`, `o:method`): the lookup
                    // and any `__index` chain of plain tables, inline.
                    if (container.isHeap() and container.heapType() == .table and key.isHeap()) {
                        break :blk self.heapKeyChainGet(table.Table.fromHeader(container.asHeap()), key);
                    }
                    break :blk null;
                };
                if (hit) |v| {
                    regs.set(instr.a, v);
                    return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
                } else {
                    @branchHint(.cold);
                    return slowTail(mode, st, pc, instr, vm, tags, payloads);
                }
            }
        }.h;
    }

    /// `get_index` off its fast paths: `indexGet`, with its metamethods,
    /// grid deflation and errors.
    fn opGetIndexSlow(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const v = (vm.indexGetOp(regs.get(instr.b), regs.get(instr.c), 0) catch |e| return parkErr(st, e)) orelse return enterMetaFrame(mode, st, vm);
                regs.set(instr.a, v);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opSetIndex(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                // Array fast-path mirror of `.get_index`: an in-bounds integer
                // store whose value already fits the current lane is the exact
                // work `Table.set`'s in-bounds branch does (table.zig:121 →
                // `setInPlace`, which with a fitting value is just `encode` —
                // no widen, no `migrateFromHash`, no allocation). `setInLane`
                // (array.zig:209) is that allocation-free `encode`. A
                // lane-missing value, append (`i == len+1`), out-of-range,
                // float/nil/NaN key, or non-table all fall through to the
                // unchanged `indexSet`, which owns widen/append/hash/delete.
                //
                // Both fast paths call nothing; everything else leaves for
                // `opSetIndexSlow`, so a fast store saves no registers.
                const self = vm;
                const container = regs.get(instr.a);
                const key = regs.get(instr.b);
                const val = regs.get(instr.c);
                // A frozen table (doc 76 §5) takes neither lane: `indexSet`
                // raises.
                fast: {
                    if (container.isHeap() and container.asHeap().isWritableTable() and key.isInt()) {
                        const tbl = table.Table.fromHeader(container.asHeap());
                        const i = key.asInt();
                        // A grid store is an outer row (re)assignment — a
                        // Phase 5 deflation trigger owned by `indexSet`; never
                        // raw-stored here (and `fits(nil)` is `true`, so
                        // without this guard a `nil` store would reach
                        // `array.get` on a grid).
                        if (!tbl.array.isGrid() and array.ArrayPart.inArray(i, tbl.array.asize) and tbl.array.fits(val)) {
                            // `__newindex` fires only for an *absent* key on a
                            // metatable-bearing table. A metatable-free table
                            // (the overwhelming common case — one predictable
                            // load) takes the raw store directly; with a
                            // metatable, only a present (non-nil) slot may be
                            // stored raw — a hole routes through `indexSet`.
                            if (tbl.metatable == null or !tbl.array.get(@intCast(i)).isNil()) {
                                tbl.array.setInLane(@intCast(i), val);
                                self.heap.writeBarrier(&tbl.header, val); // no-op until Phase 4
                                break :fast;
                            }
                        }
                        const asize: i64 = @intCast(tbl.array.asize);
                        if ((i == asize and asize < tbl.array.cap) or (tbl.array.cap == 0 and @as(u64, @bitCast(i)) <= 1))
                            return coldTail(mode, st, pc, instr, vm, tags, payloads);
                    }
                    // Heap-key mirror (`t.name = v`): a key live in the hash
                    // part takes a non-nil value in place, which is what
                    // `Table.set` does for it (`HashPart.put`'s live arm: no
                    // rehash, no new key), and `__newindex` never fires for a
                    // present key. A deletion, a new key, and a grid take
                    // `indexSet`.
                    if (container.isHeap() and container.asHeap().isWritableTable() and key.isHeap() and !val.isNil()) {
                        const tbl = table.Table.fromHeader(container.asHeap());
                        if (!tbl.array.isGrid()) {
                            if (tbl.hash.liveHeapNode(key)) |n| {
                                n.value = val;
                                self.heap.writeBarrier(&tbl.header, val); // no-op until Phase 4
                                break :fast;
                            }
                        }
                    }
                    return slowTail(mode, st, pc, instr, vm, tags, payloads);
                }
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// `set_index` off its fast paths: `indexSet`, with `__newindex`,
    /// appends, deletions, grid deflation and errors.
    fn opSetIndexSlow(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                (vm.indexSetOp(regs.get(instr.a), regs.get(instr.b), regs.get(instr.c), 0) catch |e| return parkErr(st, e)) orelse return enterMetaFrame(mode, st, vm);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// `set_index`'s append lane (`opSetIndex` leaves for it when the int key
    /// is `#t`'s successor and the array has room, or the table has no array
    /// storage yet and the key is 0 or 1; a full array's growth is
    /// `opSetIndexSlow`'s): an append into allocated capacity (`t[#t+1] = v`,
    /// a constructor's next positional) is a store and nothing else, which
    /// `indexSet` → `Table.set` would reach through four calls. A fresh
    /// table goes on to `opSetIndexSeed`, anything else to `opSetIndexSlow`.
    fn opSetIndexAppend(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const t = table.Table.fromHeader(regs.get(instr.a).asHeap());
                const val = regs.get(instr.c);
                if (!t.appendInCap(regs.get(instr.b).asInt(), val))
                    return setIndexSeedTail(mode, t.array.cap == 0, st, pc, instr, vm, tags, payloads);
                vm.heap.writeBarrier(&t.header, val); // no-op until Phase 4
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// `set_index`'s seed lane: a fresh table's first store at key 0 or 1,
    /// one allocation rather than `indexSet` → `Table.set` → `seedAt`. Its
    /// own handler, so the allocator call stays out of `opSetIndexAppend` and
    /// an append saves no registers. Anything else takes `opSetIndexSlow`.
    fn opSetIndexSeed(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const t = table.Table.fromHeader(regs.get(instr.a).asHeap());
                const val = regs.get(instr.c);
                const seeded = t.seedFresh(vm.gpa, regs.get(instr.b).asInt(), val) catch |e| return parkErr(st, e);
                if (!seeded) return slowTail(mode, st, pc, instr, vm, tags, payloads);
                vm.heap.writeBarrier(&t.header, val); // no-op until Phase 4
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// Doc 72 P1: `set_list a, b, c, aux` stores a constructor's run of
    /// positional values, `R[a .. a + b)` or, after a trailing call or `...`,
    /// up to `reg_top`, into `R[c]` at keys `aux ..`. `Table.storeRun` takes its leading
    /// appends in one step; the rest are stored one at a time, the
    /// `set_index`es a constructor used to compile to. Values above the
    /// window are read off the whole stack, as a multret `call` reads them.
    fn opSetList(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            /// The run's values, from the register file.
            const Run = struct {
                vm: *Vm,
                first: usize,
                pub fn get(self: Run, i: usize) Value {
                    return self.vm.regGet(self.first + i);
                }
            };

            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const vals: Run = .{ .vm = vm, .first = st.base + instr.a };
                const n: usize = if (instr.b == bytecode.all_results) blk: {
                    vm.reg_top_pending = false;
                    break :blk vm.reg_top - vals.first;
                } else instr.b;
                const tv = vm.regGet(st.base + instr.c);
                const t = table.Table.fromHeader(tv.asHeap());
                const k0: i64 = instr.aux;
                const stored = t.storeRun(vm.gpa, k0, vals, n) catch |e| return parkErr(st, e);
                var i: usize = 0;
                while (i < stored) : (i += 1) vm.heap.writeBarrier(&t.header, vals.get(i)); // no-op until Phase 4
                while (i < n) : (i += 1) {
                    vm.indexSet(tv, Value.int(k0 + @as(i64, @intCast(i))), vals.get(i)) catch |e| return parkErr(st, e);
                }
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// Doc 73 §7: `intrinsic a, b` is `R[a]` = the task library's
    /// function `b` (`ast.Intrinsic`), compiling the library the first time.
    fn opIntrinsic(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const lib = vm.taskLib() catch |e| return parkErr(st, e);
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                regs.set(instr.a, lib.get(Value.int(@as(i64, instr.b) + 1)));
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// Doc 68 §5.1: step the resumable native `b` of the activation running
    /// this (`native_act.zig`), against the frame's registers: then make the
    /// call it laid out, or return. Its state is the registers', so a step
    /// starts where the last one stopped, wherever the call between went.
    ///
    /// The call is the activation's `.call` instruction, made here rather
    /// than dispatched, so its Lua callee enters as a `.native_call`. The
    /// frame stands at that instruction while it runs, as if dispatched: a
    /// native callee finds its call there.
    fn opNativeAct(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                _ = pc;
                // Not a step of the program: take back the count the
                // dispatch just made (`dispatchPostGc` did not index it).
                vm.safepoint_seq -= 1;
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const next = switch (@as(native_act.Kind, @fromBackingInt(@intCast(instr.b)))) {
                    .sort => stdtable.sortStep(vm, regs),
                    .gsub => stdstring.gsubStep(vm, regs),
                    .dofile => stdload.dofileStep(vm, regs),
                    .require => stdpackage.requireStep(vm, regs),
                    .tostring => tostringStep(vm, regs),
                    .print => printStep(vm, regs),
                } catch |e| return parkErr(st, e);
                switch (next) {
                    .call => {
                        const at = native_act.call_pc;
                        st.frame.pc = at;
                        return callTail(mode, .native_act, st, at + 1, &st.code[at], vm, tags, payloads);
                    },
                    // Into the `ret` with no dispatch: it is no step either.
                    .done => {
                        st.frame.pc = native_act.ret_pc;
                        return @call(.always_tail, opRet(mode), .{ st, native_act.ret_pc, &st.code[native_act.ret_pc], vm, tags, payloads });
                    },
                }
            }
        }.h;
    }

    /// Doc 66 P2: `get_field a, b, c` is `R[a] = R[b][K[c]]` with `K[c]` an
    /// interned string, `get_index` without the key's `load_const`. The fast
    /// lane is `get_index`'s heap-key lane: the lookup and any `__index`
    /// chain of plain tables, inline. It declines a grid, so it never
    /// allocates; everything else leaves for `opGetFieldSlow`.
    fn opGetField(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const container = regs.get(instr.b);
                if (container.isHeap() and container.heapType() == .table) {
                    if (vm.heapKeyChainGet(table.Table.fromHeader(container.asHeap()), st.proto.constants[instr.c])) |v| {
                        regs.set(instr.a, v);
                        return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
                    }
                }
                return slowTail(mode, st, pc, instr, vm, tags, payloads);
            }
        }.h;
    }

    /// `get_field` off its fast lane: `indexGet`, as `opGetIndexSlow`.
    fn opGetFieldSlow(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const v = (vm.indexGetOp(regs.get(instr.b), st.proto.constants[instr.c], 0) catch |e| return parkErr(st, e)) orelse return enterMetaFrame(mode, st, vm);
                regs.set(instr.a, v);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// Doc 66 P2: `set_field a, b, c` is `R[a][K[b]] = R[c]` with `K[b]` an
    /// interned string. The fast lane is `set_index`'s heap-key lane: a key
    /// live in the hash part takes a non-nil value in place. A deletion, a
    /// new key, a grid and a frozen table take `opSetFieldSlow`.
    fn opSetField(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const container = regs.get(instr.a);
                const val = regs.get(instr.c);
                if (container.isHeap() and container.asHeap().isWritableTable() and !val.isNil()) {
                    const tbl = table.Table.fromHeader(container.asHeap());
                    if (!tbl.array.isGrid()) {
                        if (tbl.hash.liveHeapNode(st.proto.constants[instr.b])) |n| {
                            n.value = val;
                            vm.heap.writeBarrier(&tbl.header, val); // no-op until Phase 4
                            return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
                        }
                    }
                }
                return slowTail(mode, st, pc, instr, vm, tags, payloads);
            }
        }.h;
    }

    /// `set_field` off its fast lane: `indexSet`, as `opSetIndexSlow`.
    fn opSetFieldSlow(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                (vm.indexSetOp(regs.get(instr.a), st.proto.constants[instr.b], regs.get(instr.c), 0) catch |e| return parkErr(st, e)) orelse return enterMetaFrame(mode, st, vm);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opGetIndex2(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                // Fused two-level read `R[a] = R[b][R[c]][R[aux]]`. On a grid
                // (doc 14) this reads the flat cell directly — the *only* grid
                // reader, so it never mints a `row_view`. On a nested table it
                // is exactly two `indexGet`s, semantically identical to the
                // unfused form (metatables on either level still dispatch).
                const container = regs.get(instr.b);
                const key1 = regs.get(instr.c);
                const key2 = regs.get(@as(u16, @intCast(instr.aux)));
                regs.set(instr.a, (vm.fusedGetOp(container, key1, key2) catch |e| return parkErr(st, e)) orelse return enterMetaFrame(mode, st, vm));
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opSetIndex2(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                // Fused two-level store `R[a][R[b]][R[c]] = R[aux]`. The grid
                // inflation trigger and the in-grid cell store (with
                // reshape-on-overflow) live in `fusedStore` (doc 14, Phase 4b).
                const container = regs.get(instr.a);
                const key1 = regs.get(instr.b);
                const key2 = regs.get(instr.c);
                const val = regs.get(@as(u16, @intCast(instr.aux)));
                (vm.fusedStoreOp(container, key1, key2, val) catch |e| return parkErr(st, e)) orelse return enterMetaFrame(mode, st, vm);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    // ---- globals ----
    fn opGetGlobal(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                // Fast path: the global is where this name's slot hint says.
                // It calls nothing, so the handler needs no saved registers;
                // everything else tail-calls the slow handler.
                const hints = st.proto.global_slot_hints;
                const hit: ?Value = if (instr.b < hints.len)
                    vm.globals.heapHintHit(st.proto.constants[instr.b], hints[instr.b])
                else
                    null;
                if (hit) |v| {
                    const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                    regs.set(instr.a, v);
                    return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
                } else {
                    @branchHint(.cold);
                    return slowTail(mode, st, pc, instr, vm, tags, payloads);
                }
            }
        }.h;
    }

    /// `get_global` when the slot hint misses (or the proto has none): the
    /// full lookup, which also moves the hint to where the global was found.
    fn opGetGlobalSlow(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const key = st.proto.constants[instr.b];
                const hints = st.proto.global_slot_hints;
                const v = if (instr.b < hints.len) vm.globals.getHinted(key, &hints[instr.b]) else vm.globals.get(key);
                regs.set(instr.a, v);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opSetGlobal(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const self = vm;
                const v = regs.get(instr.a);
                const key = st.proto.constants[instr.b];
                const hints = st.proto.global_slot_hints;
                // Doc 76 §5: `table.freeze(_G)` ends global assignment.
                if (self.globals.isReadonly()) return parkErr(st, Error.ReadonlyTable);
                const stored = if (instr.b < hints.len)
                    self.globals.setHinted(self.gpa, key, v, &hints[instr.b])
                else
                    self.globals.set(self.gpa, key, v);
                stored catch |e| return parkErr(st, e);
                self.heap.writeBarrier(&self.globals.header, v); // no-op until Phase 4
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// Doc 76 §3.3: `set_global`, refusing a global that is already set.
    fn opDefGlobal(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const v = regs.get(instr.a);
                const key = st.proto.constants[instr.b];
                const hints = st.proto.global_slot_hints;
                const hint: ?*u32 = if (instr.b < hints.len) &hints[instr.b] else null;
                const old = if (hint) |h_| vm.globals.getHinted(key, h_) else vm.globals.get(key);
                if (!old.isNil()) return parkErr(st, Error.GlobalDefined);
                if (vm.globals.isReadonly()) return parkErr(st, Error.ReadonlyTable);
                const stored = if (hint) |h_| vm.globals.setHinted(vm.gpa, key, v, h_) else vm.globals.set(vm.gpa, key, v);
                stored catch |e| return parkErr(st, e);
                vm.heap.writeBarrier(&vm.globals.header, v);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    // ---- functions ----
    fn opClosure(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const child = st.proto.protos[instr.b];
                const cl = vm.makeClosure(st.closure, child, st.base) catch |e| return parkErr(st, e);
                regs.set(instr.a, Value.heap(&cl.header));
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opGetUpval(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                regs.set(instr.a, st.closure.upvalue(instr.b).get());
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opSetUpval(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const self = vm;
                const v = regs.get(instr.a);
                const uv = st.closure.upvalue(instr.b);
                uv.set(v);
                self.heap.writeBarrier(&uv.header, v); // no-op until generational
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// Doc 58: the loop marker (LuaJIT `BC_LOOP`). B1: a pure no-op — it
    /// always falls through, and its `aux` (the loop's exit offset) is never
    /// a jump.
    // Doc 58 §4.2: the loop marker (LuaJIT `BC_LOOP`) is the back-edge of a
    // `while`/`repeat` loop. It always "takes" it — execution falls through to
    // `pc`, which IS the loop header (the body start), so hot counting, trace
    // entry, gates and coverage run exactly once per iteration keyed on the
    // body start, exactly as `for_loop` does. With tracing off it is a no-op.
    fn opLoop(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                if (vm.trace.config.enabled)
                    return @call(.always_tail, gatedBackEdgeHandler(mode), .{ st, pc, instr, vm, tags, payloads });
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opCloseUpvalues(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                vm.closeUpvaluesFrom(st.base + instr.a);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// Doc 76 §6: `tbc a, b`, where a to-be-closed variable is declared.
    fn opTbc(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const v = regs.get(instr.a);
                if (v.isTruthy() and vm.metamethod(v, vm.mm.close).isNil()) return parkErr(st, Error.NonClosable);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// Doc 76 §6.3: `tfor_prep a, aux`, a generic `for` with a closing value
    /// entering: `tbc` of R[a+4] moved to R[a], then the jump to the test.
    fn opTforPrep(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                const v = regs.get(@as(usize, instr.a) + 4);
                regs.set(instr.a, v);
                if (v.isTruthy() and vm.metamethod(v, vm.mm.close).isNil()) return parkErr(st, Error.NonClosable);
                return dispatchTail(mode, st, applyJump(pc, instr.aux), vm);
            }
        }.h;
    }

    /// Whether the to-be-closed variables of `proto` in scope at `pc`, in
    /// registers `>= from` of window `regs`, are all nil or false, so that
    /// closing them runs nothing. The common case by far: a generic `for`'s
    /// closing value is nearly always nil.
    inline fn closesNothing(proto: *const Proto, regs: RegWindow, pc: usize, from: u16) bool {
        for (proto.tbc_vars) |tv| {
            if (tv.reg >= from and tv.openAt(pc) and regs.get(tv.reg).isTruthy()) return false;
        }
        return true;
    }

    /// Doc 76 §6: `close a`, where to-be-closed variables go out of scope.
    /// Call-free unless a `__close` has to run (`opCloseSlow`).
    fn opClose(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                if (!closesNothing(st.proto, regs, pc - 1, instr.a))
                    return @call(.always_tail, opCloseSlow(mode), .{ st, pc, instr, vm, tags, payloads });
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opCloseSlow(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                @branchHint(.cold); // keep outlined — see gcTrampoline's note
                _ = pc;
                _ = tags;
                _ = payloads;
                return closeStep(mode, st, vm, instr, no_close_cursor, 0);
            }
        }.h;
    }

    /// Doc 76 §6: `ret_close a, b`, a `return` in the scope of to-be-closed
    /// variables: they close, then it is `ret`. Straight to `ret` when that
    /// runs nothing.
    fn opRetClose(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                if (!closesNothing(st.proto, regs, pc - 1, 0))
                    return @call(.always_tail, opRetCloseSlow(mode), .{ st, pc, instr, vm, tags, payloads });
                return @call(.always_tail, opRet(mode), .{ st, pc, instr, vm, tags, payloads });
            }
        }.h;
    }

    fn opRetCloseSlow(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                @branchHint(.cold); // keep outlined — see gcTrampoline's note
                _ = pc;
                _ = tags;
                _ = payloads;
                // `return f()`: the values wait in the multret span, which
                // `closeStep` keeps covered and pending again for `ret`.
                const span: u32 = if (instr.b == bytecode.all_results) blk: {
                    vm.reg_top_pending = false;
                    break :blk @intCast(vm.reg_top - (st.base + instr.a));
                } else 0;
                return closeStep(mode, st, vm, instr, no_close_cursor, span);
            }
        }.h;
    }

    /// `closeStep`'s cursor before any variable is closed: above every
    /// register.
    const no_close_cursor = std.math.maxInt(u16);

    /// Doc 76 §6, doc 68 P2: the next close of `close`/`ret_close` `ins` at
    /// the top frame's pc, of the to-be-closed variables open there in
    /// registers `>= from` (its operand; 0 for `ret_close`) and below
    /// `cursor`, highest first. A Lua `__close` runs as a `.finish_op`
    /// frame carrying the variable's register as the cursor, and its return
    /// comes back here (`finishOp`); a native or callable one runs in place,
    /// protected, and its error goes to the rest (`closeRaised`), as does the
    /// stack overflow of a Lua one whose frame does not fit. With none
    /// left, `close` goes on to the next instruction and `ret_close` is the
    /// `ret` it fuses. `span` is how many values a `return f()` returns:
    /// they may reach past the window, so `stack_top` covers them while the
    /// closes run, and they are pending again for the `ret`. An error
    /// leaves `stack_top` raised for the catcher, as a fault does.
    inline fn closeStep(comptime mode: ExecMode, st: *ExecState, vm: *Vm, ins: *const Instr, cursor: u16, span: u32) HandlerResult {
        const self = vm;
        const p = st.frame.pc;
        const proto = st.proto;
        const base = st.base;
        const from: u16 = if (ins.op == .close) ins.a else 0;
        const multret = ins.op == .ret_close and ins.b == bytecode.all_results;
        const span_end = base + ins.a + span;
        if (multret) self.stack_top = @max(self.stack_top, span_end);
        var i = proto.tbc_vars.len;
        while (i > 0) {
            i -= 1;
            const tv = proto.tbc_vars[i];
            if (tv.reg < from or tv.reg >= cursor or !tv.openAt(p)) continue;
            const v = self.regGet(base + tv.reg);
            if (!v.isTruthy()) continue;
            const handler = self.metamethod(v, self.mm.close);
            if (handler.isHeap() and handler.heapType() == .function) {
                if (self.pushMetaFrame(Closure.fromHeader(handler.asHeap()), &.{ v, Value.nil() }, 0, tv.reg, span))
                    return enterMetaFrame(mode, st, vm)
                else |e| if (!catchable(e)) return parkErr(st, e);
                // No room for its frame, which is that `__close`'s own error:
                // `callClose` meets the same overflow and returns it, for
                // the rest.
            }
            if (self.callClose(v, Value.nil()) catch |e| return parkErr(st, e)) |err|
                return parkErr(st, self.closeRaised(p, from, tv.reg, err));
        }
        if (ins.op == .close) return dispatchTail(mode, st, p + 1, vm);
        self.stack_top = base + st.regs.n;
        if (multret) self.setPendingTop(span_end);
        return @call(.always_tail, opRet(mode), .{ st, p + 1, ins, vm, st.regs.tags, st.regs.payloads });
    }

    // ---- calls ---- a Lua call pushes a frame and reloads onto it; a native
    // runs inline (no frame) as the current frame's top activity.
    fn opCall(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                return callTail(mode, .call, st, pc, instr, vm, tags, payloads);
            }
        }.h;
    }

    /// The callee slot of the call `instr` (a `.call` or an `itern`, `of`)
    /// makes, as `bytecode.callOperandsOf` has it. Read from `instr` at each
    /// use, like `.call`'s handler always did: holding the operands from the
    /// top of `callTail` costs `.call` registers across its whole body.
    inline fn callA(comptime of: bytecode.OpCode, instr: *const Instr) u16 {
        return if (of == .itern) instr.a + 3 else instr.a;
    }

    /// The argument count operand of `callA`'s call.
    inline fn callB(comptime of: bytecode.OpCode, instr: *const Instr) u16 {
        return if (of == .itern) 2 else instr.b;
    }

    /// How `enterCallee` enters its closure.
    const CalleeEntry = enum {
        /// The call's own callee (or its `__call` handler): counted toward
        /// the callee's head anchor.
        call,
        /// The function after `pcall`/`xpcall` (doc 68 §5).
        pcall,
        xpcall,
        /// A resumable native's activation (doc 68 §5.1), in the call of the
        /// native, which stays in the callee slot.
        activation,
        /// The call an activation makes for its native (a `table.sort`
        /// comparator): not counted toward the callee's head anchor, as a
        /// `callValue` call never was. A head trace entered from tier-0 on
        /// every comparison costs more than the comparator saves (TODO.md).
        native_call,

        /// How far past the call's base the callee's arguments start, less
        /// one: past `f` for `pcall`, past `f, handler` for `xpcall`.
        fn shift(self: CalleeEntry) usize {
            return switch (self) {
                .call, .activation, .native_call => 0,
                .pcall => Protect.pcall.shift(),
                .xpcall => Protect.xpcall.shift(),
            };
        }
    };

    /// Enter closure `cl` for the call `instr` (a `callTail` opcode) makes,
    /// as `entry` says, with `nargs` arguments `entry.shift()` registers
    /// past the call's argument start: lay out its window, freeze the
    /// caller's resume cursor, push the frame, reload `st` onto it and
    /// dispatch its first instruction. A `call` or `activation` frame's
    /// results land at the call's base. A protected call's (doc 68 §5)
    /// function sits after `pcall` (`xpcall`, and its handler), and its
    /// results land one past the base, one fewer of them. A failed push
    /// parks its error, leaving the caller faulting at the call.
    ///
    /// `base` and `call_a` are the caller's own `st.base` and `callA`: read
    /// again here, behind the caller's stores, they cost every Lua call ~3
    /// instructions (callgrind, recursive-fib). The return wiring is read
    /// from `instr` at the push, as the closure arm always did.
    inline fn enterCallee(comptime mode: ExecMode, comptime of: bytecode.OpCode, comptime entry: CalleeEntry, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, base: usize, call_a: usize, cl: *const Closure, nargs: usize) HandlerResult {
        const shift = comptime entry.shift();
        const self = vm;
        const cp = cl.proto;
        const a: usize = call_a + shift;
        // The callee window sits above the caller's window AND
        // above the argument span (doc 61 P1, LuaJIT's vararg
        // frame layout). A dynamic (`all_results`) span can end
        // past the caller window; laying the callee at the
        // window end would overwrite the surplus varargs it
        // then reads, and make the param copy below overlap.
        // A fixed span always fits, so this is the window end.
        const callee_base = @max(base + st.proto.num_registers, base + a + 1 + nargs);
        const depth = self.depth;
        if (depth >= self.depthLimit()) return parkErr(st, Error.StackOverflow);
        if (callee_base + cp.num_registers > self.regCapacity()) return parkErr(st, Error.StackOverflow);
        // Lay out the callee window: bind fixed params
        // (nil-fill any not supplied), nil the rest.
        // Straight-line and allocation-free — these slots sit
        // above the current `stack_top` until `pushFrame`
        // raises it, so no safepoint may intervene here (none
        // does).
        // The lane pointers live in locals: a `u8` tag store may alias
        // `self` as far as the compiler knows, which made it reload both
        // on every register. The argument span ends at or below
        // `callee_base`, so the forward copy never overlaps.
        const tags = self.tags.ptr;
        const payloads = self.payloads.ptr;
        const src = base + a + 1;
        const nfix = @min(cp.num_params, nargs);
        const nil = Value.nil();
        var i: usize = 0;
        while (i < cp.num_registers) : (i += 1) {
            const fixed = i < nfix;
            tags[callee_base + i] = if (fixed) tags[src + i] else @backingInt(nil.tag);
            payloads[callee_base + i] = if (fixed) payloads[src + i] else nil.payload.bits;
        }
        // Varargs cursor: a vararg callee handed more args
        // than it has fixed params keeps the surplus where
        // they already sit — below `callee_base`, in the
        // caller's window or in the span above it. They stay valid (the stack slab never
        // moves) and GC-rooted (`forEachRootHeader` scans the
        // whole live prefix) for the callee's lifetime.
        // Recorded per-callee so a non-vararg or no-surplus
        // callee gets a zero cursor (never inherits one).
        const va_count: usize = if (cp.is_vararg and nargs > cp.num_params) nargs - cp.num_params else 0;
        const va_base: usize = if (va_count > 0) base + a + 1 + cp.num_params else 0;
        // Freeze the caller's resume cursor (already one past
        // this call), push the callee, and reload onto it.
        // Doc 61 §4.3: a caller suspended at a Lua call is
        // out of flight with `pc` one past a `.call`.
        std.debug.assert(!st.frame.in_flight);
        st.frame.pc = pc;
        const ret_dest: u16 = callA(of, instr) + @min(shift, 1);
        const ret_count: u16 = if (shift == 0 or instr.c == bytecode.all_results) instr.c else instr.c -| 1;
        // The depth and capacity checks above are the push's own, so the
        // trusted push cannot fail, and `loadPushedFrame` publishes the
        // region context `pushFrameVararg` would have stored twice.
        // The callee's image goes into its frame's cache at the push, the
        // fill `cachedCodeFor` would make on the fresh frame's miss.
        const code = self.closureCode(cl, cp);
        if (self.trace.glue) |g|
            self.glueCall(g, pc - 1, cp, entry == .pcall or entry == .xpcall, entry == .activation or entry == .native_call);
        self.pushFrameImage(cl, cp.num_registers, callee_base, ret_dest, ret_count, va_base, va_count, code, self.trace.registry.entry_registry.image_gen);
        const regs = loadFrame(st, vm, depth + 1, &self.frames[depth], cl, callee_base, code);
        if (entry == .call) {
            // Doc 44: count this SUCCESSFUL Lua-callee entry
            // toward the callee's function-head anchor (after the
            // push — failed calls never count). A hot verdict
            // sets `pending_call_anchor`; the very next prologue
            // (the dispatchTail below lands on callee pc 0) arms
            // it under `.full` — never here (T-2/T-3 discipline).
            // `st.code` is the callee's image, just reloaded above
            // — passing it makes the patched steady state hash-free
            // (doc 44 D9 S1).
            self.trace.onCallEntry(cp, st.base, st.frame.call_seq, st.code);
            // A hot verdict under `.fast` needs the `.full`
            // prologue's consumer (step 10b) at callee pc 0 —
            // park and flip, exactly the back-edge arming
            // discipline (`runFastPath` holds `.full` while the
            // pending exists; it is consumed on the very next
            // prologue, so the stint is one instruction on a
            // mismatch).
            if (mode == .fast and self.trace.pending_call_anchor != null)
                return .switch_mode;
        } else if (entry == .native_call) {
            // The activation's cycle has no back-edge, the T3 handoff point
            // (`backEdgeEpilogue`): a recording that aborted on its
            // `native_act`, or any stint that sent it `.full`, would hold
            // `.full` for the rest of the native. Its calls hand off
            // instead, parked at the callee's pc 0, which the re-entry
            // dispatches with the one prologue it gets in either mode.
            if (mode == .full and self.runFastPath()) {
                st.frame.pc = 0;
                return .switch_mode;
            }
        } else if (shift != 0) {
            // Below the new window: the caller's slots, rewired now
            // that the push can no longer fail.
            const pa = base + call_a;
            self.regSet(pa, Value.boolean(true));
            if (shift == 2) self.regSet(pa + 1, self.regGet(pa + 2));
            st.frame.ctl.protect = if (shift == 2) .xpcall else .pcall;
            // Not counted toward the function's head anchor
            // (`onCallEntry`), as a `callValue` entry never was: a head
            // trace entered from tier-0 costs more than a small body
            // saves (TODO.md), and this keeps a protected call's
            // tiering what it was. Loops inside it still trace.
        }
        // Reloaded onto the callee frame; tail-dispatch its
        // first instruction with a full prologue
        // (GC/seq/suspend/recording) — exactly one prologue at
        // the call boundary (T-2).
        return dispatchTailFrom(mode, st, 0, &code[0], vm, regs.tags, regs.payloads);
    }

    /// A native callee's error edge in `callTail`. A native that checked
    /// its arguments and signals an entry (`entrySignal`: `pcall`/`xpcall`
    /// of a Lua function, `coroutine.resume`/`yield`) has `opEntry` do it
    /// in its place. Any other error parks as before.
    inline fn nativeFailed(comptime mode: ExecMode, comptime of: bytecode.OpCode, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64, e: anyerror, entry_top: usize) HandlerResult {
        const kind = entrySignal(e) orelse return parkErr(st, narrowError(e));
        // The native returned without running anything: undo its call's
        // bookkeeping.
        st.frame.in_flight = false;
        vm.stack_top = entry_top;
        st.entry = kind;
        return @call(.always_tail, opEntry(mode, of), .{ st, pc, instr, vm, tags, payloads });
    }

    /// What a native that signalled an entry (`nativeFailed`) asked the
    /// call `instr` (a `callTail` opcode) to do. Out of line, so the call
    /// handlers carry only the signal test.
    ///
    /// `pcall`/`xpcall` (doc 68 §5, LuaJIT's `FRAME_PCALL`): the call
    /// becomes a call of the Lua function after it, in a frame tagged
    /// `ctl.protect`, and `pcall` gets no frame. The arguments already sit
    /// after the function, so nothing moves. The call's first result,
    /// `true`, goes into `pcall`'s own (dead) slot, and the frame's results
    /// land just above it through the ordinary return wiring. `xpcall`'s
    /// handler moves into that first result slot, where a catch reads it.
    ///
    /// `coroutine.resume`/`yield` (doc 73): a switch to another stack
    /// (`enterResume`, `enterYield`).
    ///
    /// A resumable native (doc 68 §5.1): the call becomes a call of the
    /// native's activation (`native_act.zig`) with the same arguments, which
    /// carries on from the state it left (`act_seed`). The native stays in
    /// the callee slot; the activation's results land there, as its own
    /// would have.
    fn opEntry(comptime mode: ExecMode, comptime of: bytecode.OpCode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                _ = tags;
                _ = payloads;
                return switch (st.entry) {
                    .pcall => enter(.pcall, st, pc, instr, vm),
                    .xpcall => enter(.xpcall, st, pc, instr, vm),
                    .co_resume => enterResume(mode, of, st, pc, instr, vm),
                    .co_yield => enterYield(mode, of, st, pc, instr, vm),
                    .co_wrap => enterWrap(mode, of, st, pc, instr, vm),
                    .native_act => enterActivation(st, pc, instr, vm),
                };
            }

            inline fn enter(comptime entry: CalleeEntry, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm) HandlerResult {
                const a: usize = callA(of, instr);
                const shift = comptime entry.shift();
                const cl = Closure.fromHeader(vm.regGet(st.base + a + 1).asHeap());
                return enterCallee(mode, of, entry, st, pc, instr, vm, st.base, a, cl, entryArgCount(of, st, instr, vm) - shift);
            }

            /// A fresh closure per activation, as any call of a closure
            /// constructor makes one: the object ids it takes are the same
            /// in every run of the program, where a VM-wide cached one's
            /// would depend on where the run started. The frame roots it
            /// from the push, and no safepoint comes between.
            ///
            ///
            /// Once any image exists, its code memo is filled here with the
            /// proto's canonical code. An activation's proto never has an
            /// image: it has no loop, its entry is not counted
            /// (`enterCallee`), and the return hook refuses a system proto
            /// before it settles anything, so no anchor arises in it. Left
            /// to `closureCode`, a fresh closure pays the image hash on
            /// every activation. With no image `closureCode` reads no memo,
            /// so the fill is skipped.
            inline fn enterActivation(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm) HandlerResult {
                const kind = vm.act_seed.?.kind;
                const proto = native_act.protoOf(kind);
                const cl = vm.heap.newClosure(proto, 0) catch |e| return parkErr(st, e);
                const reg = &vm.trace.registry.entry_registry;
                if (reg.code_images.count() != 0) {
                    // Guarded: an unguarded assert still makes the lookup.
                    if (std.debug.runtime_safety) std.debug.assert(reg.codeFor(proto).ptr == proto.code.ptr);
                    cl.code_memo = proto.code.ptr;
                    cl.code_memo_gen = reg.image_gen;
                }
                return enterCallee(mode, of, .activation, st, pc, instr, vm, st.base, callA(of, instr), cl, entryArgCount(of, st, instr, vm));
            }
        }.h;
    }

    /// `callTail`'s argument count for the call `instr` again, for
    /// `opEntry`: only the native's argument check ran since, which moves
    /// no `reg_top`.
    inline fn entryArgCount(comptime of: bytecode.OpCode, st: *const ExecState, instr: *const Instr, vm: *const Vm) usize {
        const b = callB(of, instr);
        return if (b == bytecode.all_results) vm.reg_top - (st.base + callA(of, instr) + 1) else b;
    }

    /// Doc 73: `coroutine.resume(co, ...)`, made by `instr`. The resumer
    /// stops at the call, out of flight with `pc` one past it, and `co`
    /// runs on its own stack until it yields, returns or fails; then the
    /// resumer continues with the call's results (`returnToResumer`).
    inline fn enterResume(comptime mode: ExecMode, comptime of: bytecode.OpCode, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm) HandlerResult {
        const lo = st.base + callA(of, instr);
        const co = coroutine.Thread.fromHeader(vm.regGet(lo + 1).asHeap());
        return enterCoroutine(mode, of, st, pc, instr, vm, co, false, LaneSpan{ .vm = vm, .lo = lo + 2, .n = entryArgCount(of, st, instr, vm) - 1 });
    }

    /// Doc 73: the call `instr` of a `coroutine.wrap` function, a resume of
    /// its bound coroutine with the call's arguments, whose results the
    /// call takes without resume's `true`.
    inline fn enterWrap(comptime mode: ExecMode, comptime of: bytecode.OpCode, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm) HandlerResult {
        const lo = st.base + callA(of, instr);
        const wrap = function.Native.fromHeader(vm.regGet(lo).asHeap());
        const co = coroutine.Thread.fromHeader(wrap.bound[0].asHeap());
        return enterCoroutine(mode, of, st, pc, instr, vm, co, true, LaneSpan{ .vm = vm, .lo = lo + 1, .n = entryArgCount(of, st, instr, vm) });
    }

    /// `enterResume`/`enterWrap`: the resumer stops at the call, and `co`
    /// runs with `args`; the call's results land at its base slot
    /// (`returnToResumer`).
    inline fn enterCoroutine(comptime mode: ExecMode, comptime of: bytecode.OpCode, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, co: *coroutine.Thread, wrapped: bool, args: LaneSpan) HandlerResult {
        const self = vm;
        const lo = st.base + callA(of, instr);
        const resumer_frame = st.frame;
        std.debug.assert(!resumer_frame.in_flight);
        self.resumeInto(co, args) catch |e| return parkErr(st, e);
        co.ret_lo = lo;
        co.ret_c = instr.c;
        co.sync = false;
        co.wrapped = wrapped;
        resumer_frame.pc = pc;
        // A coroutine is never the context a dispatch was entered in.
        std.debug.assert(co != st.entry_ctx);
        return enterContext(mode, st, vm);
    }

    /// Doc 73: `coroutine.yield(...)`, made by `instr` in the running
    /// coroutine (`yield` checked it can). The coroutine stops at the
    /// call, and its resumer continues with `true` and the values.
    inline fn enterYield(comptime mode: ExecMode, comptime of: bytecode.OpCode, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm) HandlerResult {
        const self = vm;
        const co = self.current.?;
        const lo = st.base + callA(of, instr);
        const n = entryArgCount(of, st, instr, vm);
        const frame = st.frame;
        if (co == st.entry_ctx) {
            // The dispatch was entered to run this coroutine, so a Zig
            // resume (`resumeSync`) runs it: stop the dispatch, and it
            // takes the values from here.
            std.debug.assert(co.sync);
            co.xfer_lo = lo + 1;
            co.xfer_n = n;
        } else {
            self.returnToResumer(Value.boolean(true), LaneSpan{ .vm = self, .lo = lo + 1, .n = n }, .suspended) catch |e| return parkErr(st, e);
        }
        co.yield_lo = lo;
        co.yield_c = instr.c;
        frame.pc = pc;
        if (co == st.entry_ctx) return .yielded;
        return enterContext(mode, st, vm);
    }

    /// Doc 73: the running coroutine's body frame returned `n` values at
    /// `lo` (`opRet`, which closed its upvalues): it is dead, and its
    /// resumer continues with `true` and the values.
    fn opCoroutineReturn(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                _ = pc;
                _ = tags;
                _ = payloads;
                // `opRet`'s count again; it consumed a pending `reg_top`,
                // which still holds the span's end.
                const lo = st.base + instr.a;
                const n: usize = if (instr.op == .halt) 0 else if (instr.b == bytecode.all_results) vm.reg_top - lo else instr.b;
                vm.returnToResumer(Value.boolean(true), LaneSpan{ .vm = vm, .lo = lo, .n = n }, .dead) catch |e| return parkErr(st, e);
                return enterContext(mode, st, vm);
            }
        }.h;
    }

    /// Dispatch the top frame of the context a switch just loaded, with its
    /// stop depth, from its resume cursor.
    inline fn enterContext(comptime mode: ExecMode, st: *ExecState, vm: *Vm) HandlerResult {
        st.stop_depth = stopFor(vm, st.entry_ctx, st.entry_stop);
        // A pending exit anchor names a pc of the stack left behind.
        vm.trace.clearPendingExitAnchor();
        reloadTopFrame(st);
        return dispatchTail(mode, st, st.frame.pc, vm);
    }

    /// The generic native call (`callTail`'s native arm): argument scratch,
    /// the `in_flight`/`stack_top` cover, the indirect call, the result
    /// writes. Also the fallback of every `opCallFast` shape it doesn't take,
    /// which calls with `protocol` the plain or multi one the native has
    /// under its fast path.
    inline fn callNative(comptime mode: ExecMode, comptime of: bytecode.OpCode, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64, base: usize, a: usize, nat: *function.Native, nargs: usize, protocol: std.meta.Tag(function.Native.CallProtocol)) HandlerResult {
        const self = vm;
        const nwanted: usize = instr.c;
        // Doc 61 P2: a dynamic argument span can end past the
        // window, above `stack_top`. Cover it for the call:
        // the GC roots it, and a re-entry lays its window (and
        // gathers its natives' scratch) above it. Restored on
        // success; an error leaves it raised for the catcher,
        // which resets `stack_top` when it discards frames.
        const entry_top = self.stack_top;
        const args_end = base + a + 1 + nargs;
        if (args_end > entry_top) self.stack_top = args_end;
        // Doc 61 §4.2: the frame is in flight at this `.call`
        // for the native's whole duration, so every frame a
        // callback or a host entry pushes above it finds its
        // caller marked. Cleared on success; an error leaves it
        // set for the catcher, like `stack_top`.
        std.debug.assert(!st.frame.in_flight);
        st.frame.in_flight = true;
        // Materialize the args into the absolute-indexed
        // boundary scratch so the native ABI keeps speaking
        // `[]Value` after the register file split (SoA). The
        // scratch is laid out at the same absolute slot
        // indices as the registers, so the `out`-aliases-`args`
        // overlap multi natives rely on is preserved exactly;
        // nesting is safe because a deeper call parks its own
        // args at higher absolute indices.
        const args = self.gatherScratch(base + a + 1, base + a + 1 + nargs);
        // `all` = the caller wants *every* result (dynamic
        // count, the producer half of `print(unpack(t))` /
        // `return f()`): results land starting at `regs[a]`
        // and `reg_top` records their end for the adjacent
        // consumer. Otherwise a concrete `nwanted` is written
        // and the tail nil-padded.
        //
        // Three native shapes, in priority order:
        //  1. effect native (clock/getenv/…): one result
        //     through the record/replay boundary — effects are
        //     inherently single.
        //  2. multi-result native: write straight into the
        //     destination slots. `out` aliases `args` (see
        //     NativeMultiFn), which is why the native reads
        //     its args first. For `all`, `out` spans to the
        //     end of the register stack (bounded → no OOB; the
        //     native caps at `out.len`).
        //  3. otherwise (pure single, or a multi native with
        //     0/1 wanted): call `func` (the primary-value
        //     projection) and write one.
        // A native call is a trace barrier (recording aborts
        // at it), so none of this touches the JIT.
        const all = nwanted == bytecode.all_results;
        // Safety builds only: in ReleaseFast the assert would become an
        // assumption, and LLVM would branch on the fields again.
        if (std.debug.runtime_safety) std.debug.assert(nat.protocolConsistent());
        switch (protocol) {
            .host => {
                // Embedder host fn (doc 59 §3.5): the results land
                // in the destination slots from `regs[a]`. The
                // host wrote them to a private buffer
                // (`callHostNative`), so they never aliased
                // `args` or anything a nested call wrote.
                const out_lo = base + a;
                const want: usize = if (all) self.regCapacity() -| out_lo else nwanted;
                if (out_lo + want > self.regCapacity()) return parkErr(st, Error.StackOverflow);
                const res = self.callHostNative(nat, args, want, false) catch |e| return parkErr(st, e);
                const produced = res.len;
                // Straight-line from here to the register writes —
                // no allocation, so the results (rooted only via
                // the host's park/refs) can't be swept mid-copy.
                var k: usize = 0;
                while (k < produced) : (k += 1) self.regSet(out_lo + k, res[k]);
                if (all) {
                    std.debug.assert(!self.reg_top_pending);
                    self.reg_top = base + a + produced;
                    self.reg_top_pending = true;
                } else {
                    while (k < nwanted) : (k += 1) self.regSet(base + a + k, Value.nil());
                }
            },
            .effect => {
                const result = performEffect(self, nat.effect.?, nat, args) catch |e| return parkErr(st, e);
                if (all) self.stampSingleResult(base, a, result) else writeSingleResult(st.regs, a, nwanted, result);
            },
            .plain => {
                const result = nat.func(@ptrCast(self), args) catch |e| return nativeFailed(mode, of, st, pc, instr, vm, tags, payloads, e, entry_top);
                if (all) self.stampSingleResult(base, a, result) else writeSingleResult(st.regs, a, nwanted, result);
            },
            .fast => unreachable,
            .multi => if (all or nwanted >= 2) {
                // `out` aliases `args` in scratch (same overlap as
                // the old stack slices); the native writes results
                // into scratch, then we scatter them back into the
                // registers.
                const out = if (all) self.scratchOut(base + a, self.regCapacity()) else self.scratchOut(base + a, base + a + nwanted);
                const produced = nat.multi.?(@ptrCast(self), args, out) catch |e| return nativeFailed(mode, of, st, pc, instr, vm, tags, payloads, e, entry_top);
                if (all) {
                    if (produced > out.len) return nativeFailed(mode, of, st, pc, instr, vm, tags, payloads, Error.StackOverflow, entry_top);
                    std.debug.assert(!self.reg_top_pending);
                    self.scatterScratch(base + a, base + a + produced);
                    self.reg_top = base + a + produced;
                    self.reg_top_pending = true;
                } else {
                    var k: usize = produced;
                    while (k < nwanted) : (k += 1) out[k] = Value.nil();
                    self.scatterScratch(base + a, base + a + nwanted);
                }
            } else {
                const result = nat.func(@ptrCast(self), args) catch |e| return nativeFailed(mode, of, st, pc, instr, vm, tags, payloads, e, entry_top);
                if (all) self.stampSingleResult(base, a, result) else writeSingleResult(st.regs, a, nwanted, result);
            },
        }
        st.frame.in_flight = false;
        self.stack_top = entry_top;
        return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
    }

    /// Doc 70: a call to a builtin with a tier-0 fast path (`.fast` protocol).
    /// `fastResult` takes the shapes it is sure of straight from the
    /// register lanes; every other shape, every error included, runs the
    /// native itself through `callNative`, so the native stays the one
    /// definition of its semantics. A fast body never allocates, raises or
    /// re-enters the VM, so it needs neither `in_flight` nor the
    /// `stack_top` cover.
    fn opCallFast(comptime mode: ExecMode, comptime of: bytecode.OpCode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const a: usize = callA(of, instr);
                const base = st.base;
                // `callTail` resolved a dynamic count already (and cleared
                // `reg_top_pending`); `reg_top` still marks the span's end.
                const nargs: usize = if (callB(of, instr) == bytecode.all_results) vm.reg_top - (base + a + 1) else callB(of, instr);
                const nat = function.Native.fromHeader(st.regs.get(a).asHeap());
                if (fastResult(vm, nat.protocol.fast, st.regs, a + 1, nargs)) |result| {
                    if (instr.c == bytecode.all_results) vm.stampSingleResult(base, a, result) else writeSingleResult(st.regs, a, instr.c, result);
                    return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
                }
                return callNative(mode, of, st, pc, instr, vm, tags, payloads, base, a, nat, nargs, if (nat.multi != null) .multi else .plain);
            }
        }.h;
    }

    /// `.call`'s body, shared with `itern`'s fallback (doc 66 P1) and with
    /// a resumable native's step (doc 68 §5.1): `of` names the opcode whose
    /// handler makes the call, and the operands are the call `instr` makes
    /// (`callA`/`callB`; `c` is the same field for both). For `.native_act`
    /// `instr` is its activation's `.call`, whose Lua callee enters as a
    /// `.native_call`. Each `of` instantiates its own helpers (`opCallFast`,
    /// `opEntry`): sharing `.call`'s with `opNativeAct` cost every Lua call
    /// 8 instructions on `recursive-fib` (doc 68 §12), as LLVM stopped
    /// inlining them into `opCall`.
    inline fn callTail(comptime mode: ExecMode, comptime of: bytecode.OpCode, st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
        comptime std.debug.assert(of == .call or of == .itern or of == .native_act);
        const entry: CalleeEntry = comptime if (of == .native_act) .native_call else .call;
        const self = vm;
        const a: usize = callA(of, instr);
        const base = st.base;
        // Resolve the argument count first: nothing before it may
        // fail. `all_results` (the consumer half of dynamic multret,
        // e.g. the outer `print` in `print(unpack(t))`) takes every
        // value the immediately-preceding producer left, from the
        // first argument slot up to `reg_top`. Taking it clears
        // `reg_top_pending`, which must not outlive a fault here.
        // Doc 61 §5 (B): the frame keeps the span's end, so a
        // collection while it is in flight here (a native or
        // `__call` callee, or a fault under `xpcall`) masks the
        // unwritten window above it.
        const nargs: usize = if (callB(of, instr) == bytecode.all_results) blk: {
            self.reg_top_pending = false;
            st.frame.multret_top = @intCast(@min(self.reg_top - base, st.proto.num_registers));
            break :blk self.reg_top - (base + a + 1);
        } else callB(of, instr);
        const callee = st.regs.get(a);
        if (!callee.isHeap()) return parkErr(st, Error.TypeError);
        switch (callee.heapType()) {
            .function => {
                const cl = Closure.fromHeader(callee.asHeap());
                // The proto is read before the push, so `cl` need not
                // live across it (`onCallEntry` below).
                return enterCallee(mode, of, entry, st, pc, instr, vm, base, a, cl, nargs);
            },
            .native => {
                const nat = function.Native.fromHeader(callee.asHeap());
                // Doc 70: a builtin with a fast path runs it in its own
                // handler, so its bodies stay out of this arm's register
                // allocation.
                const protocol = std.meta.activeTag(nat.protocol);
                if (protocol == .fast) return @call(.always_tail, opCallFast(mode, of), .{ st, pc, instr, vm, tags, payloads });
                return callNative(mode, of, st, pc, instr, vm, tags, payloads, base, a, nat, nargs, protocol);
            },
            // `__call`: a non-callable heap value (typically a table)
            // with a `__call` metamethod is invoked as
            // `handler(value, args...)`. A nil/non-heap callee, or a
            // callee whose `__call` chain bottoms out in a non-callable,
            // stays the located "attempt to call a <type> value" fault.
            else => {
                const handler = self.metamethod(callee, self.mm.call);
                if (handler.isNil()) return parkErr(st, Error.TypeError);
                // Doc 68 P2: a Lua handler is entered as an ordinary
                // frame, as LuaJIT and 5.4's `luaD_tryfuncTM` do: shift
                // `[callee, args...]` up one slot, put the handler in
                // `R[a]`, and call it with one more argument. The
                // compiler lays every call out at the register top, so
                // the slot past the span is free; `enterCallee` pushes
                // at once, so no safepoint sees the shifted span masked.
                if (handler.isHeap() and handler.heapType() == .function) {
                    const lo = base + a;
                    const hi = lo + 1 + nargs;
                    if (hi >= self.regCapacity()) return parkErr(st, Error.StackOverflow);
                    const lane_tags = self.tags.ptr;
                    const lane_payloads = self.payloads.ptr;
                    var k = hi;
                    while (k > lo) : (k -= 1) {
                        lane_tags[k] = lane_tags[k - 1];
                        lane_payloads[k] = lane_payloads[k - 1];
                    }
                    self.regSet(lo, handler);
                    return enterCallee(mode, of, entry, st, pc, instr, vm, base, a, Closure.fromHeader(handler.asHeap()), nargs + 1);
                }
                // A native handler, or a `__call` table chaining to
                // another, still runs nested through `callValue`
                // (bounded by `native_reentry_depth`; a cycle surfaces
                // as a catchable StackOverflow, never a hang). The
                // arguments already sit contiguously as
                // `[callee, args...]` at `stack[base+a..]` — exactly the
                // handler's argument list; `callValue` reads it before
                // writing results. Results honour `nwanted`/
                // `all_results` like the native arm.
                const nwanted: usize = instr.c;
                // Doc 61 P2, as in the native arm: cover a dynamic
                // argument span past the window while the handler runs.
                const entry_top = self.stack_top;
                const args_end = base + a + 1 + nargs;
                if (args_end > entry_top) self.stack_top = args_end;
                // `[callee, args...]` is exactly the handler's
                // argument list — gather it into the absolute-indexed
                // scratch (the result `out` aliases it, same overlap
                // as the old stack slices; `callValue` reads its args
                // before writing out).
                const call_args = self.gatherScratch(base + a, base + a + 1 + nargs);
                if (nwanted == bytecode.all_results) {
                    const n = self.callValue(handler, call_args, self.scratchOut(base + a, self.regCapacity())) catch |e| return parkErr(st, e);
                    std.debug.assert(!self.reg_top_pending);
                    self.scatterScratch(base + a, base + a + n);
                    self.reg_top = base + a + n;
                    self.reg_top_pending = true;
                } else {
                    const out = self.scratchOut(base + a, base + a + nwanted);
                    const n = self.callValue(handler, call_args, out) catch |e| return parkErr(st, e);
                    var k: usize = n;
                    while (k < nwanted) : (k += 1) out[k] = Value.nil();
                    self.scatterScratch(base + a, base + a + nwanted);
                }
                self.stack_top = entry_top;
            },
        }
        // The native and `__call` arms run inline (no frame push) and
        // leave `pc` one past the call, exactly like a straight-line
        // op, so they thread to the next instruction. (The `.function`
        // arm never reaches here — it tail-dispatches after reloading
        // onto the callee frame.)
        return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
    }

    // ---- returns ---- pop this frame; copy results into the parent's window
    // (or, for the bottom frame, hand the `FrameResult` to `run`/`exec`'s
    // caller). Close any upvalues over this frame first. Shared by `.ret` and
    // `.halt` (the old combined arm).
    fn opRet(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                // Frame pop ahead: lanes change under this handler, so it
                // works through `st` and dispatches on the general path
                // (`tags`/`payloads` only pass through to a coroutine's
                // return).
                const self = vm;
                const a: usize = instr.a;
                const base = st.base;
                if (self.trace.glue) |g| self.glueRet(g, st, pc - 1, instr);
                self.closeUpvaluesFrom(base);
                // Resolve how many values this frame returns. `ret a
                // all_results` (the producer half of `return f()` /
                // `return unpack(t)`) returns everything the
                // immediately-preceding multret call left, from `a` up to
                // `reg_top`.
                const ret_count: u32 = if (instr.op != .halt and instr.b == bytecode.all_results) blk: {
                    self.reg_top_pending = false;
                    break :blk @intCast(self.reg_top - (base + a));
                } else if (instr.op != .halt) instr.b else 0;
                const result: FrameResult = .{ .reg = @intCast(a), .count = ret_count };
                if (self.depth == st.stop_depth) {
                    // Doc 73: the body frame of a coroutine this dispatch
                    // resumed. Through the cold table: inlined here, its
                    // calls cost every return a spill.
                    if (self.current != st.entry_ctx)
                        return coldTail(mode, st, pc, instr, vm, tags, payloads);
                    // Pop the boundary frame. For the top level
                    // (stop_depth == 1) this nets `depth == 0` exactly as
                    // before; for a reentrant `callValue`
                    // (stop_depth == entry_depth + 1) it leaves the outer
                    // frames intact at `depth == entry_depth`. Results stay in
                    // this frame's window (at `base + result.reg`) until the
                    // caller copies them out — `stack_top` is not shrunk here,
                    // so the live-register scan still roots them.
                    self.trace.dropRegionActivation(st.frame.call_seq);
                    self.depth -= 1;
                    st.step = .{ .finished = result };
                    return .finished;
                }
                // Copy results into the parent *while* `stack_top` still
                // covers this (callee) window — no allocation or safepoint
                // between here and the `stack_top` shrink below, so a result
                // can't be collected before it lands in the parent's (scanned)
                // registers. `want` uses the stored return-wiring, never a
                // re-decode of the caller's call instruction. When the caller
                // wanted *all* results (`call … c=all_results`, e.g.
                // `print(g())`), take everything the callee produced and stamp
                // `reg_top` so the parent's adjacent consumer instruction can
                // expand them.
                // Doc 68 P2: a metamethod's frame finishes its parent's
                // instruction instead (`finishOp`), out of line.
                if (st.frame.ctl.cont != .none)
                    return @call(.always_tail, opRetFinish(mode), .{ st, pc, instr, vm, tags, payloads });
                const depth = self.depth;
                const parent = &self.frames[depth - 2];
                const wants_all = st.frame.ret_count == bytecode.all_results;
                const want: usize = if (wants_all) result.count else st.frame.ret_count;
                const dst = parent.base + st.frame.ret_dest;
                const src = base + result.reg;
                // Lane pointers in locals (`enterCallee`'s window fill has
                // the why). `dst` sits below `src` (the parent's window is
                // under this one), so the forward copy reads each source
                // before any store reaches it.
                var k: usize = 0;
                while (k < want) : (k += 1) {
                    self.regSet(dst + k, if (k < result.count)
                        self.regGet(src + k)
                    else
                        Value.nil());
                }
                if (wants_all) {
                    std.debug.assert(!self.reg_top_pending);
                    self.reg_top = dst + want;
                    self.reg_top_pending = true;
                }
                // Pop and reload locals onto the parent (its `pc` is already
                // past the call), shrinking `stack_top` to the parent's
                // window. Then tail-dispatch the parent's next instruction
                // with exactly one full prologue (T-3).
                // With no profit windows open, dropping the activation only
                // invalidates a matching region context, and `loadFrame`
                // republishes the context for the parent right after: skip
                // the dead store (doc 69 P3).
                if (self.returnNeedsRegionDrop())
                    self.trace.dropRegionActivation(st.frame.call_seq);
                self.depth = depth - 1;
                const parent_cl = parent.closure;
                const parent_base = parent.base;
                const code = self.cachedCodeFor(parent, parent_cl.proto);
                const regs = loadFrame(st, vm, depth - 1, parent, parent_cl, parent_base, code);
                self.stack_top = parent_base + regs.n;
                // Doc 44 D12b: count this return toward the CALLER's
                // continuation anchor at the frozen cursor (`st` is the
                // caller now; `st.code` its freshly-reloaded image). The
                // boundary return above never reaches here, so `stop_depth`
                // returns are structurally excluded. A hot verdict sets
                // `pending_ret_anchor`; the very next prologue (the
                // dispatchTail below lands on the resume pc) arms it under
                // `.full` — park and flip in `.fast`, the opCall discipline.
                // Only with tracing on, so a tier-0 return makes no call. A
                // protected frame's return is `pcall`'s (doc 68 §5), which
                // never counted (`enterCallee`'s head-anchor note). Nor is a
                // return into a resumable native's activation, a system
                // proto (`noteResume`'s refusal, tested here so a comparison
                // makes no call). The
                // popped frame is still intact at `frames[depth]`; reading
                // its tag here, not before the pop, keeps nothing live
                // across the calls above (a spill cost every return ~4
                // instructions).
                if (std.debug.runtime_safety) self.trace.glue_probe.returned(self.frames[depth - 1].call_seq, parent);
                if (self.trace.config.enabled and self.frames[depth - 1].ctl.protect == .none and !st.proto.system)
                    self.trace.onRetResume(st.proto, @intCast(st.frame.pc), st.base, st.frame.call_seq, st.code);
                if (mode == .fast and self.trace.pending_ret_anchor != null)
                    return .switch_mode;
                const resume_pc = parent.pc;
                return dispatchTailFrom(mode, st, resume_pc, &code[resume_pc], vm, regs.tags, regs.payloads);
            }
        }.h;
    }

    /// Doc 68 P2: dispatch the metamethod frame `pushMetaFrame` just pushed,
    /// from its first instruction, in this chain: `enterCallee`'s reload,
    /// with one full prologue at the boundary. Leaving the chain through
    /// `.switch_mode` instead rebuilt the dispatch state in `execImpl` on
    /// every metamethod call (+3% on `bench/stdlib/meta_calls.lua`).
    inline fn enterMetaFrame(comptime mode: ExecMode, st: *ExecState, vm: *Vm) HandlerResult {
        const depth = vm.depth;
        const f = &vm.frames[depth - 1];
        const cl = f.closure;
        const code = vm.cachedCodeFor(f, cl.proto);
        const regs = loadFrame(st, vm, depth, f, cl, f.base, code);
        return dispatchTailFrom(mode, st, 0, &code[0], vm, regs.tags, regs.payloads);
    }

    /// Doc 68 P2: `opRet` (after the upvalues are closed) for a `.finish_op`
    /// frame, a metamethod `pushMetaFrame` pushed. Only its first result
    /// matters: the frame is popped, its parent leaves flight, and
    /// `finishOp` completes the instruction the parent is at. Not counted
    /// toward a continuation anchor (`onRetResume`): the parent is in the
    /// middle of an instruction, not past a call.
    fn opRetFinish(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                @branchHint(.cold); // keep outlined — see gcTrampoline's note
                _ = pc;
                _ = tags;
                _ = payloads;
                const self = vm;
                const base = st.base;
                const a: usize = instr.a;
                const count: usize = if (instr.b == bytecode.all_results) blk: {
                    self.reg_top_pending = false;
                    break :blk self.reg_top - (base + a);
                } else instr.b;
                // A Zig local from here on: nothing collects before
                // `finishOp` stores it or passes it to a call, which roots
                // its arguments.
                const result = if (count >= 1) self.regGet(base + a) else Value.nil();
                const phase = st.frame.ctl.phase;
                const cursor = st.frame.ret_dest;
                const span = st.frame.close_span;
                if (self.returnNeedsRegionDrop())
                    self.trace.dropRegionActivation(st.frame.call_seq);
                const depth = self.depth;
                self.depth = depth - 1;
                const parent = &self.frames[depth - 2];
                const parent_cl = parent.closure;
                const code = self.cachedCodeFor(parent, parent_cl.proto);
                const regs = loadFrame(st, vm, depth - 1, parent, parent_cl, parent.base, code);
                self.stack_top = parent.base + regs.n;
                parent.in_flight = false;
                if (std.debug.runtime_safety) self.trace.glue_probe.finished(self.frames[depth - 1].call_seq);
                return finishOp(mode, st, vm, regs, result, phase, cursor, span);
            }
        }.h;
    }

    /// Doc 68 P2, Lua's `luaV_finishOp`: complete the instruction the top
    /// frame is at, whose metamethod's frame just returned `result`. The
    /// instruction is read from the canonical code (a JIT image may have
    /// patched the slot), and its operands from the registers again, as an
    /// unfused sequence would read them. `phase` is the fused op's step;
    /// `cursor` and `span` are a `close`'s payload (`closeStep`). A fault
    /// raised here names the instruction.
    /// Whether `finishOp` completes `op`: the instructions a metamethod's
    /// frame can be pushed for. Keyframe restore checks a continuation's
    /// caller against it.
    pub fn finishesOp(op: bytecode.OpCode) bool {
        return switch (op) {
            .neg, .bnot, .len, .concat, .tostr, .get_index, .get_field, .eq, .ne, .lt, .le, .gt, .ge => true,
            .set_index, .set_field, .get_index2, .set_index2, .close, .ret_close => true,
            else => bytecode.arithFormOf(op) != null or bytecode.cmpBranchOf(op) != null,
        };
    }

    inline fn finishOp(comptime mode: ExecMode, st: *ExecState, vm: *Vm, regs: RegWindow, result: Value, phase: u1, cursor: u16, span: u32) HandlerResult {
        const p = st.frame.pc;
        const ins = &st.proto.code[p];
        const next = p + 1;
        switch (ins.op) {
            .neg, .bnot, .len, .concat, .get_index, .get_field => regs.set(ins.a, result),
            .tostr => regs.set(ins.a, vm.tostringAnswer(result) catch |e| return parkErr(st, e)),
            .eq, .lt, .le, .gt, .ge => regs.setBool(ins.a, result.isTruthy()),
            .ne => regs.setBool(ins.a, !result.isTruthy()),
            .set_index, .set_field => {},
            .get_index2 => {
                const key2 = regs.get(@as(u16, @intCast(ins.aux)));
                const v = if (phase == 1) result else (vm.indexGetOp(result, key2, 1) catch |e|
                    return parkErr(st, vm.fusedSecondFault(result, key2, false, e))) orelse return enterMetaFrame(mode, st, vm);
                regs.set(ins.a, v);
            },
            .set_index2 => if (phase == 0) {
                (vm.indexSetOp(result, regs.get(ins.c), regs.get(@as(u16, @intCast(ins.aux))), 1) catch |e|
                    return parkErr(st, vm.fusedSecondFault(result, regs.get(ins.c), true, e))) orelse return enterMetaFrame(mode, st, vm);
            },
            .close, .ret_close => return closeStep(mode, st, vm, ins, cursor, span),
            else => if (bytecode.arithFormOf(ins.op) != null) {
                regs.set(ins.a, result);
            } else if (bytecode.cmpBranchOf(ins.op) != null) {
                return cmpBranchTail(mode, st, next, ins, vm, result.isTruthy());
            } else unreachable,
        }
        return dispatchTail(mode, st, next, vm);
    }

    // ---- varargs ---- read the current frame's `...` cursor. The
    // surplus-arg region lives below `base` (in the caller's window), stable
    // and GC-rooted; these never relocate it.
    fn opVarargFirst(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                regs.set(instr.a, if (st.frame.varargs_count >= 1) vm.regGet(st.frame.varargs_base) else Value.nil());
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opVarargLen(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                regs.set(instr.a, Value.int(@intCast(st.frame.varargs_count)));
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opVarargGet(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                const regs: RegWindow = .{ .tags = tags, .payloads = payloads, .n = st.regs.n };
                // 1-based, bounds-checked; out of range or non-int index → nil.
                const idx_v = regs.get(instr.b);
                var out = Value.nil();
                if (idx_v.isInt()) {
                    const idx = idx_v.asInt();
                    if (idx >= 1 and idx <= @as(i64, @intCast(st.frame.varargs_count))) {
                        out = vm.regGet(st.frame.varargs_base + @as(usize, @intCast(idx - 1)));
                    }
                }
                regs.set(instr.a, out);
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    fn opVarargSpread(comptime mode: ExecMode) *const HandlerFn {
        return struct {
            fn h(st: *ExecState, pc: usize, instr: *const Instr, vm: *Vm, tags: [*]u8, payloads: [*]u64) HandlerResult {
                // The dynamic-multret producer half: copy every vararg into
                // R[a..a+count) and stamp `reg_top` for the adjacent consumer
                // (a `call`/`ret` with `all_results`). Bound against the whole
                // stack, not the static window — like the native multret, the
                // values may land above `stack_top`, covered by the
                // `reg_top_pending` safepoint suppression until consumed.
                const self = vm;
                std.debug.assert(!self.reg_top_pending);
                const count = st.frame.varargs_count;
                const dest = st.base + instr.a;
                if (dest + count > self.regCapacity()) return parkErr(st, Error.StackOverflow);
                var k: usize = 0;
                while (k < count) : (k += 1) self.regSet(dest + k, self.regGet(st.frame.varargs_base + k));
                self.reg_top = dest + count;
                self.reg_top_pending = true;
                return dispatchTailFrom(mode, st, pc, instrNext(instr), vm, tags, payloads);
            }
        }.h;
    }

    /// Doc 42 §4.4: the back-edge epilogue — the Phase 5 hotness seam,
    /// coverage attribution, `onBackEdge`, the same-anchor trial walk /
    /// tier-entry machinery, and the T3 fast/slow handoff, moved verbatim from
    /// the bottom of the old dispatch loop. Reached only via `backEdgeHandler`
    /// when a backward (or self) jump took `pc` to `<= cur_pc` — a loop
    /// back-edge whose target is the loop header (anchor) — while
    /// `trace.config.enabled`; inert otherwise (the jump handlers thread
    /// straight past it).
    ///
    /// `noinline` is mandatory (doc 42 §4.4): an ordinary function would be
    /// re-inlined by ReleaseFast into every jump handler, re-creating exactly
    /// the layout coupling this arc removes. Two invariants: it never writes
    /// the jump target into `frame.pc` (the trampoline owns the mode-switch
    /// park; `frame.pc` stays at the executed back-edge until the next
    /// prologue), and every image-generation reload point stays inside it.
    noinline fn backEdgeEpilogue(comptime mode: ExecMode, st: *ExecState, pc: usize, instr: *const Instr) BackEdgeDirective {
        const self = st.vm;
        const proto = st.proto;
        const regs = st.regs;
        // Copy the presented (canonical) instruction up front: `instr` may
        // point at `patch.orig`, which is only guaranteed stable until the
        // next entry-patch drain — and this epilogue runs drains. The copy
        // makes every later read (`for_trips` below, future edits) safe by
        // construction instead of by ordering argument.
        const inst: Instr = instr.*;
        const anchor_pc: u32 = @intCast(pc);
        // JIT coverage (gated): arriving at a back-edge means tier-0 just
        // interpreted one loop-body iteration. Classify it covered (a trace
        // exists at this anchor — the fallback-despite-a-trace smell) vs
        // uncovered, and charge the cycles that body iteration took (the span
        // since the last coverage event — another back-edge or a trace-region
        // exit) to this anchor. Trace-run iterations/cycles are counted
        // separately (`onSideExit` + the trace-exec bracket in
        // `enterSelectedTrace`); the two are disjoint (a trace's committed
        // count excludes the deopt iteration tier-0 redoes on side-exit), so
        // there is no double count.
        if (self.trace.config.coverage) {
            const now = trace.readCycles();
            // `tailEnterLoop` presents the back-edge with no lap behind it.
            if (!self.trace.coverage_no_lap)
                self.trace.noteInterpIter(proto, anchor_pc, trace.cycleDelta(now, self.trace.last_event_tsc));
            self.trace.coverage_no_lap = false;
            self.trace.last_event_tsc = now;
        }
        // Cheap direct-mapped hot-count pre-filter. A gated/dead loop (the
        // canonical case: nsieve's array-growing init loop, which can't be
        // traced) skips the per-back-edge hashmap bookkeeping in `onBackEdge`
        // + the trace-entry lookup entirely — it just decrements a `u16` slot
        // and falls back to tier-0. The global `tick` still advances (inside
        // `skipBackEdge`), so a transiently gated loop's backoff cooldown
        // keeps elapsing across the skip. Hot traced loops and warming loops
        // keep a 0 slot and always take the slow path below, so their
        // behaviour is unchanged.
        // Doc 63 §5.9: a suspended JIT still counts (`skipBackEdge` advances
        // the hot slot and `tick`), but everything past it is a JIT decision
        // or JIT-state write — the recorder's slab base, selection, cached
        // entry, the skip windows — so the whole slow path is skipped.
        if (!self.trace.skipBackEdge(proto, anchor_pc) and !self.jitSuspended(mode)) {
            // Doc 43 §3.1 (P0a): hand the recorder this frame's absolute slab base
            // so a fresh arming can decide open-upvalue aliasing. Any arm inside
            // `onBackEdge` reads it immediately; a stale value between arms is
            // never consumed.
            self.trace.pending_anchor_base = st.base;
            self.trace.onBackEdge(proto, anchor_pc, regs);

            // Phase 6 tier-1a entry: if a trace is cached for this loop header
            // and we're not mid-recording, execute it. `irinterp.execute`
            // returns with `regs` coherent for the header — it side-exits
            // *before* committing a partial iteration — so we resume
            // **without** advancing `pc`: tier-0 then re-runs the loop header
            // to redo the (pure, side-effect-free) deopt iteration. A trace is
            // only ever entered at exactly its anchor pc, so re-entry is
            // sound. Per-entry trip-count gating: for a numeric-`for`, decline
            // to enter the trace when the remaining iteration count is below
            // `min_trip_entry` — tier-0 runs the short loop and we skip the
            // `onSideExit` penalty, so the inner loop's trivial large-stride
            // runs never gate its profitable long runs. `null` for any
            // non-`for_loop` back-edge (while/repeat) ⇒ always eligible. A
            // `for_prep` entering its body arrives here too, with the first
            // index already in `R[a]`, exactly as a `for_loop` back-edge leaves it.
            const a: usize = inst.a;
            const for_trips: ?u64 = if (inst.op == .for_loop or inst.op == .for_prep)
                forRemainingTrips(regs.get(a), regs.get(a + 1), regs.get(a + 2))
            else
                null;
            const eligible = self.trace.config.execute and !self.trace.isRecording() and
                !self.trace.isGated(.{ .proto = proto, .pc = anchor_pc, .proto_id = proto.id });
            const trip_ok = for_trips == null or for_trips.? >= self.trace.config.min_trip_entry;
            if (eligible and trip_ok) {
                // A gated anchor has proven it thrashes: every entry committed
                // fewer than `min_useful` iterations until the re-entry
                // penalty maxed out. The canonical case is a
                // strictly-alternating branch (stable types, so fingerprinting
                // can't tell the arms apart) where no single straight-line
                // trace can amortize entry/exit over more than one iteration —
                // running the trace was *slower* than tier-0. Gating entry
                // (not just re-arming, as before) lets tier-0 own the loop and
                // removes the slowdown. The gate retries the anchor on an
                // exponential backoff and clears the moment an entry finally
                // proves useful, so a loop that only thrashes transiently
                // still recovers. Works on the native path too: the penalty
                // keys only on `completed`, which native execution reports.
                //
                // Same-anchor chaining: if multiple traces exist for this loop
                // header (e.g. different type specializations), try each in
                // turn until one commits at least one iteration. All traces
                // share the same loop-header re-entry deopt discipline, so
                // `regs` is valid for every attempt.
                // Same-anchor trial walk. We iterate by an explicit *visited*
                // set (`nextTraceExcluding`) rather than the single-`skip`
                // `findNextTrace`, so each candidate is tried exactly once and
                // the walk always terminates — two equal-priority traces that
                // both zero-exit would otherwise cycle `A→B→A→…` forever
                // (e.g. two stale narrow-lane traces once the live array has
                // widened past both).
                var visited: [trial_visited_cap]*trace.Trace = undefined;
                var nvisited: usize = 0;
                var any_fingerprint_matched = false;
                // Native safety net (see the skip below): set when a
                // fingerprint-matching trace at this anchor compiled to
                // native-*unsupported*. If the walk then ends with no
                // productive entry, we gate the anchor so tier-0 owns the loop
                // rather than re-walking (or falling to tier-1a) every
                // back-edge.
                var saw_native_unsupported = false;
                // Widen-eviction: traces whose `guard_lane` pins a lane the
                // live array has monotonically widened past can never match
                // again. Collect them during the trial walk and retire them
                // when we leave it — removing a trace frees the `*Trace`, so
                // we must not do it while the walk could still revisit the
                // cache. `dead` is a subset of `visited`, so it never
                // overflows past the visited cap.
                var dead: WalkDead = .{};
                var t: ?*trace.Trace = self.trace.nextTraceExcluding(proto, @intCast(pc), visited[0..0]);
                while (t) |ct| : (t = if (nvisited < visited.len)
                    self.trace.nextTraceExcluding(proto, @intCast(pc), visited[0..nvisited])
                else
                    null)
                {
                    // Mark visited *before* the body so the loop continuation
                    // excludes `ct` (and everything tried so far) — this is
                    // what makes the walk finite.
                    if (nvisited < visited.len) {
                        visited[nvisited] = ct;
                        nvisited += 1;
                    }
                    // `.link` traces are continuations entered only by exit-PC
                    // chaining after an inner loop-done exit. Never
                    // trial-enter one through the same-anchor walk, even if a
                    // malformed or future bytecode shape puts it at a
                    // back-edge pc.
                    if (ct.code.instrs.len != 0 and ct.code.instrs[ct.code.instrs.len - 1].op == .link) continue;
                    // Doc 45 D6: PRECISE traces execute on tier-1a (the
                    // snapshot-restore executor) and, since the native
                    // precise executor landed, on tier-1b when `compileImpl`
                    // accepts them. Exec-log sessions run them too (wire
                    // v7 serializes their snapshots, doc 89 §6.10). A
                    // precise candidate whose native compile BAILED falls
                    // through to tier-1a below instead of the
                    // native-unsupported skip — see that arm.
                    // --- type fingerprint (step 5) ---
                    // Skip this trace if the current register types don't
                    // match its entry type guards.  Avoids trial entries that
                    // would immediately fail on a guard_int/guard_float
                    // mismatch.  Branch-direction guards (guard_true/false)
                    // aren't fingerprinted — they depend on computed values.
                    if (!ct.code.matchesFingerprint(regs)) continue;
                    // Doc 24 D8 observation blackout: while a suspend cut or
                    // safepoint-line recording is armed, decline to enter any
                    // ALLOCATING trace (`alloc_bound > 0`) — a mid-burst
                    // observation would see a heap `next_obj_id` tier-0 only
                    // reaches after the whole burst, breaking §T-A.2 keyframe
                    // byte-identity. Identical condition to `safe_to_arm`
                    // downstream; tier-0 owns allocating loops for the
                    // window's duration. Ordered after the fingerprint so a
                    // blacked-out candidate still counts as matched (no
                    // spurious side-trace pressure).
                    if (ct.code.alloc_bound > 0 and
                        (self.suspend_ctl != null or self.record_safepoint_lines))
                    {
                        any_fingerprint_matched = true;
                        continue;
                    }
                    // Native safety net: under `--jit-native`, a trace that
                    // records but can't compile to native (unsupported op /
                    // type) would otherwise run on the tier-1a
                    // IR-interpreter, which is ~equal-to-slower than tier-0 on
                    // these bodies — so enabling native codegen *regresses*
                    // the loop vs plain tier-0. Decline to enter it (skip,
                    // never tier-1a) and note it; the post-walk fall-through
                    // gates the anchor *only* if nothing productive ran — so a
                    // native-supported sibling at the same anchor still runs
                    // and never thrashes the gate. `nativeFor` compiles lazily
                    // and memoizes the verdict, so this is one compile attempt
                    // then an O(1) `union` tag read forever (the supported
                    // path below re-reads the page).
                    if (self.trace.config.native_codegen and self.trace.nativeFor(ct) == null) {
                        // Doc 45 D6: a PRECISE candidate that failed native
                        // compilation (unsupported ref shape, materializer
                        // store budget, …) still ENTERS on tier-1a — the
                        // precise executor there is the only one that can run
                        // it, and skipping would orphan the trace forever
                        // (its recording already consumed the anchor's
                        // hot-count; nothing would ever re-record it). The
                        // tier-1a-slower-than-tier-0 rationale behind the
                        // skip is about entry-replay bodies tier-0 can
                        // replay for free; a precise body records effects
                        // tier-0 would re-execute from the anchor anyway.
                        // A committed trace is skipped as an entry-replay
                        // one is. (It entered on tier 1a while Phase 1 had
                        // no native restore: 5.3x tier 0's instructions
                        // on a loop whose trace bails in `proveKinds`.)
                        if (!ct.code.inline_effects) {
                            any_fingerprint_matched = true;
                            saw_native_unsupported = true;
                            continue;
                        }
                    }
                    // Phase 0a (doc 20): the whole per-candidate entry +
                    // receipt grammar lives in `enterSelectedTrace`; this
                    // switch is the caller-owned epilogue the safe-point drain
                    // hooks (§R3-3).
                    var wctx: TrialWalkCtx = .{
                        .visited = visited[0..nvisited],
                        .dead = &dead,
                    };
                    const directive = self.enterSelectedTrace(mode, ct, st.closure, proto, regs, st.base, pc, &wctx);
                    // Doc 20 safe-point drain: runs BEFORE acting on any
                    // directive (§R3-1) — every unpatch-producing event inside
                    // the entry routine is flushed here, same turn. Then
                    // re-resolve the fetch image if its generation moved (a
                    // Phase-1 install, or the first clone of this proto's
                    // image).
                    self.trace.drainEntryPatchWork();
                    self.refreshCodeAfter(st, &directive);
                    switch (directive) {
                        .next_candidate => |why| {
                            if (why != .mismatch) any_fingerprint_matched = true;
                        },
                        .resume_tier0 => |npc| {
                            // A `call_interp` terminal filed a continuation
                            // anchor: only a `.full` prologue can arm it.
                            if (mode == .fast and self.trace.pending_ret_anchor != null) return .{ .switch_mode_at = npc };
                            return .{ .dispatch_at = npc };
                        },
                        .switch_mode_at => |npc| return .{ .switch_mode_at = npc },
                        // Doc 87: glue link moved frames from a loop-anchor entry.
                        .resume_frame_motion => |rpc| {
                            reloadTopFrame(st);
                            if (mode == .fast and !self.runFastPath()) return .{ .switch_mode_at = rpc };
                            return .{ .dispatch_at = rpc };
                        },
                        // Doc 77 §8: only one-shot recordings close at a return.
                        .resume_closed_ret, .resume_frame_motion_closed_ret, .raise_frame_motion_at => @panic("return/frame-motion terminal from a loop-anchor entry"),
                        // Doc 45 D5: relay the precise effect error to the
                        // trampoline (which parks it — never a retry).
                        .raise_at => |r| return .{ .raise_at = r },
                        .enter_loop_at => |e| {
                            if (e.motion) reloadTopFrame(st);
                            return .{ .enter_loop_at = .{ .header = e.header, .back_edge = e.back_edge } };
                        },
                    }
                }
                // Retire traces the walk found permanently dead (lane widened
                // past their guard). Safe now that the same-anchor walk is
                // complete — removing frees the `*Trace` and would otherwise
                // dangle the iterator cursor.
                dead.retire(&self.trace);
                // All traces at this anchor failed, OOM'd, or didn't match the
                // fingerprint.  If at least one trace exists but none matched,
                // count it for side-trace recording.
                if (!any_fingerprint_matched and self.trace.hasTrace(.{ .proto = proto, .pc = anchor_pc, .proto_id = proto.id })) {
                    self.trace.countFingerprintMiss(.{ .proto = proto, .pc = anchor_pc, .proto_id = proto.id });
                }
                // Native safety net (part 2): we reach here only when no trace
                // ran productively (a productive entry returns a directive).
                // If the walk skipped a native-unsupported trace, gate the
                // anchor so its next back-edges hit the hot-count skip and
                // tier-0 owns the loop — rather than re-walking + re-compiling
                // every iteration. Guarded on "nothing productive ran", so a
                // native-supported sibling that *did* run never gets gated (it
                // returns `.dispatch_at` and bypasses this). Self-heals via
                // the gate's backoff + `onSideExit` clear.
                if (saw_native_unsupported) {
                    self.trace.gateNativeUnsupported(.{ .proto = proto, .pc = anchor_pc, .proto_id = proto.id });
                }
                // Doc 20 §R5-1 (codex post-landing blocker on 7fa7e1a): the
                // three sites above — dead-trace retirement, fingerprint-miss,
                // native-unsupported gating — all run AFTER this turn's
                // epilogue drain and can mark bound patches pending. Drain
                // again so the image and registry re-agree same-turn (the
                // `.jfor_loop` arm's §R6-1 recovery would self-heal a missed
                // one, but same-turn is the cheap, prompt path), and
                // re-resolve the fetch image if a drain moved the generation.
                self.trace.drainEntryPatchWork();
                self.refreshCode(st);
                // Coherent-state chaining (doc 16, Phase 2) diagnostic: tier-0
                // is about to run this *traced* anchor's body because no trace
                // or chain took over this back-edge — the design's REQUIRED
                // tier-0-outer-body signal. (The back-edge counter is the
                // wrong one: `onBackEdge` returns before incrementing once any
                // trace exists here, so it flattens even under full tier-0
                // fallback.) Guarded on a trace existing so untraced hot loops
                // don't inflate it; a productive trace/chain entry returns a
                // directive above and never reaches here. Under Phase 2 the
                // prime path chains instead of dropping here, so this trends
                // to ~0.
                if (self.trace.hasTrace(.{ .proto = proto, .pc = anchor_pc, .proto_id = proto.id })) {
                    self.trace.tier0_outer_body_entries +|= 1;
                }
                // Fall through to tier-0.
            } else if (eligible and !trip_ok) {
                // Declined a numeric-`for` purely on trip count: cheap-skip
                // the rest of this short invocation so its remaining
                // back-edges don't each re-pay full `onBackEdge` bookkeeping.
                // `trip - 1` exactly covers the remainder (the final
                // `for_loop` exits without a back-edge), so the window never
                // bleeds into the next invocation's (possibly profitable)
                // entry at this same anchor.
                if (for_trips.? >= 2) {
                    self.trace.armShortLoopSkip(proto, anchor_pc, for_trips.? - 1);
                }
            }
            // Reached only when no trace ran this back-edge — a successful
            // trace entry above returns a directive and never gets here. If
            // the anchor is gated, install a hot-count skip window so its next
            // back-edges bypass all of the above.
            self.trace.afterBackEdge(proto, anchor_pc);
        }
        // T3 fast/slow handoff — back-edges are the *only* point a recording
        // can arm (`onBackEdge`), so the check lives here, not
        // per-instruction. `.fast`: if a recording just armed, the loop header
        // (the next instruction) must be mirrored, which `.fast` elides —
        // re-enter `.full`. `.full`: once recording has finished or aborted
        // and no other hook is live, drop back to `.fast`. The back-edge
        // instruction itself is never part of the recorded body (its prologue
        // mirror ran before `onBackEdge` armed), so handing off here is
        // byte-identical to an always-`.full` recording run. The trampoline
        // parks `pc` before handing off, exactly as the `.suspended` path
        // does: re-entry reloads `pc = frame.pc`, so without this the other
        // mode would resume at `cur_pc` and re-run this back-edge.
        if (mode == .fast) {
            if (self.trace.isRecording()) return .{ .switch_mode_at = pc };
        } else {
            if (self.runFastPath()) return .{ .switch_mode_at = pc };
        }
        return .{ .dispatch_at = pc };
    }

    /// `R[b] .. R[c]` — string concatenation. Strings concatenate directly;
    /// numbers coerce to their text form (Lua-shaped). Anything else errors.
    /// The result is interned, and the operands' character facts stand in
    /// for the construction scan (doc 80 §4). A short result is joined on
    /// the stack, so an intern hit allocates nothing; a long one is built in
    /// the string's own allocation, so each operand is copied once.
    fn concat(self: *Vm, a: Value, b: Value) Error!Value {
        var buf_a: [64]u8 = undefined;
        var buf_b: [64]u8 = undefined;
        const pa = try concatPart(a, &buf_a);
        const pb = try concatPart(b, &buf_b);
        const len = pa.bytes.len + pb.bytes.len;

        if (len <= concat_stack_max) {
            var buf: [concat_stack_max]u8 = undefined;
            @memcpy(buf[0..pa.bytes.len], pa.bytes);
            @memcpy(buf[pa.bytes.len..len], pb.bytes);
            const s = try self.heap.internKnown(buf[0..len], .{ .cp_len = pa.cp_len + pb.cp_len, .ascii = pa.ascii and pb.ascii });
            return Value.heap(&s.header);
        }
        var sb = try string.String.Builder.init(self.gpa, len);
        defer sb.deinit(self.gpa);
        sb.append(pa.bytes, pa.cp_len, pa.ascii);
        sb.append(pb.bytes, pb.cp_len, pb.ascii);
        const s = try self.heap.internBuilt(&sb);
        return Value.heap(&s.header);
    }

    /// The string form of non-string `v` for `tostr` (doc 82 §4): its
    /// `__tostring` answer, else the rendering `tostring` and `print` use.
    /// Null when a Lua `__tostring` has been given a frame (`pushMetaFrame`),
    /// whose return `finishOp` completes.
    fn tostrValue(self: *Vm, v: Value) Error!?Value {
        const handler = self.tostringHandler(v);
        if (!handler.isNil()) {
            const r = (try self.metaCall(handler, &.{v}, 0)) orelse return null;
            return try self.tostringAnswer(r);
        }
        var buf: [128]u8 = undefined;
        return try self.heap.internValue(try io.programValueText(&buf, self.heap, v));
    }

    /// The concatenation of the `c` strings in `regs[b ..]` (`interp`): the
    /// heap's one join (`Heap.internJoin`), which the trace's `sjoin` shares.
    fn interpJoin(self: *Vm, regs: RegWindow, b: u16, c: u16) Error!Value {
        const s = try self.heap.internJoin(regs.payloads[b..][0..c]);
        return Value.heap(&s.header);
    }

    /// The metatable governing `v`, or null. A table carries its own
    /// (`Table.metatable`); every string shares the built-in `string_metatable`;
    /// no other value type has one in chunk 2a (numbers/booleans/nil/functions
    /// would need `debug.setmetatable`, which is excluded). The keystone of
    /// metamethod dispatch — every `__index`/`__newindex` (and chunk 2b's arith/
    /// compare metamethods) routes through here.
    pub fn metatableOf(self: *Vm, v: Value) ?*table.Table {
        if (!v.isHeap()) return null;
        return switch (v.heapType()) {
            .table => table.Table.fromHeader(v.asHeap()).metatable,
            .string => self.string_metatable,
            .file => self.file_metatable,
            else => null,
        };
    }

    /// Raw-fetch metamethod `name` (an interned `self.mm.*` key) from `v`'s
    /// metatable, or `nil` if `v` has no metatable or the field is absent. Pure
    /// (no dispatch) — the caller decides whether the result is a handler to call,
    /// a table to chain through, or a sentinel.
    /// Out of line: inlined, it sits in `opCall`'s frame for `__call`.
    noinline fn metamethod(self: *Vm, v: Value, name: Value) Value {
        const mt = self.metatableOf(v) orelse return Value.nil();
        return mt.getHeap(name); // a metamethod name is an interned string
    }

    // ---- chunk 2b: operator metamethod dispatch -----------------------------
    // Every operator metamethod routes through these few helpers, so the
    // dispatch semantics (operand order, handler-call shape, fault fallback)
    // live in one place. A handler call goes through `callValue` (the reentrant
    // primitive) and is therefore a trace barrier — which is exactly why the
    // recorder, whose arith/compare/eq arms abort on any non-number operand,
    // never needs to know these exist.

    /// Call a metamethod `handler` (function, native, or a `__call`-bearing
    /// value) with `args`, returning its first result (or nil). `callValue`
    /// raises `TypeError` only when `handler`'s `__call` chain bottoms out in a
    /// non-callable.
    fn callMeta(self: *Vm, handler: Value, args: []const Value) Error!Value {
        var out: [1]Value = .{Value.nil()};
        const n = try self.callValue(handler, args, &out);
        return if (n >= 1) out[0] else Value.nil();
    }

    // ---- doc 68 P2: metamethods as continuation frames ----
    // The helpers below serve the instruction the top frame is at. Each
    // returns null when it has pushed a Lua handler's frame (LuaJIT's
    // `lj_meta_*` returning NULL): the opcode handler then dispatches the
    // new frame (`enterMetaFrame`), and its return finishes the instruction
    // (`finishOp`). So the handler's body runs in
    // the same dispatch as its caller, and a suspend or a coroutine yield
    // inside it is an ordinary one.

    /// Call metamethod `handler` with `args` for the top frame's
    /// instruction. A Lua function gets a frame of its own (`pushMetaFrame`)
    /// and the result is null. Anything else, a native or a callable table,
    /// is called in place through `callValue` (a suspend due inside it still
    /// waits, doc 68 §8), and the result is its first return value.
    /// `phase` says which call of a fused `get_index2`/`set_index2` this is.
    fn metaCall(self: *Vm, handler: Value, args: []const Value, phase: u1) Error!?Value {
        if (handler.isHeap() and handler.heapType() == .function) {
            try self.pushMetaFrame(Closure.fromHeader(handler.asHeap()), args, phase, 0, 0);
            return null;
        }
        return try self.callMeta(handler, args);
    }

    /// Push Lua handler `cl` with `args` as a `.finish_op` frame above the
    /// top frame, which stays at its instruction, in flight (doc 68 §4.2).
    /// `cursor` and `span` are the continuation's payload, kept in the
    /// frame's return wiring, which a `.finish_op` frame does not use
    /// (`CallFrame.ret_dest`). Fails on the depth or register limit with
    /// nothing changed.
    fn pushMetaFrame(self: *Vm, cl: *const Closure, args: []const Value, phase: u1, cursor: u16, span: u32) Error!void {
        // Doc 63 §5.6: guest code run on an instruction's behalf can change
        // anything a trace relies on, as it did through `callValue`.
        self.heap.bumpHostEpoch();
        const parent = &self.frames[self.depth - 1];
        _ = try self.bindAndPushClosure(cl, args);
        if (self.trace.glue) |g| self.glueMetaCall(g, cl.proto);
        parent.in_flight = true;
        const f = &self.frames[self.depth - 1];
        f.ctl = .{ .cont = .finish_op, .phase = phase };
        f.ret_dest = cursor;
        f.close_span = span;
    }

    /// Binary metamethod dispatch for an operator that faulted on its raw
    /// operands. Tries `a`'s metamethod `name`, then `b`'s; the first found is
    /// called as `handler(a, b)` (`metaCall`). If neither has it, re-raise
    /// `fault` (the located arithmetic/concat/compare `TypeError`).
    fn binMeta(self: *Vm, name: Value, a: Value, b: Value, fault: Error) Error!?Value {
        var handler = self.metamethod(a, name);
        if (handler.isNil()) handler = self.metamethod(b, name);
        if (handler.isNil()) return fault;
        return self.metaCall(handler, &.{ a, b }, 0);
    }

    /// Unary metamethod dispatch (`__unm`/`__bnot`): the handler is called with
    /// the operand twice (`handler(v, v)`), matching Lua's convention.
    fn unMeta(self: *Vm, name: Value, v: Value, fault: Error) Error!?Value {
        const handler = self.metamethod(v, name);
        if (handler.isNil()) return fault;
        return self.metaCall(handler, &.{ v, v }, 0);
    }

    /// `R[a] = lhs <op> rhs` for add/sub/mul, computing the hot both-int,
    /// both-float and mixed cases directly on the raw payload lanes (no `Value`
    /// built — the SoA spill/scale win), and deferring every other operand mix
    /// to the exact `arith.*` + `arithMeta` path. Byte-identical to `arith`:
    /// the int path mirrors `Value.int(x +% y)`, the float and mixed paths
    /// `Value.float(x.toFloat() + y.toFloat())` under `@setFloatMode(.strict)`.
    /// `+ - *` on two numbers, on the raw lanes. False (nothing written) for
    /// any other operand, which is `arithGeneric`'s.
    inline fn binNum(regs: RegWindow, a: usize, o: ArithOperands, comptime base: bytecode.OpCode) bool {
        if (o.bothInt()) {
            const x: i64 = @bitCast(o.lb());
            const y: i64 = @bitCast(o.rb());
            regs.setInt(a, switch (base) {
                .add => x +% y,
                .sub => x -% y,
                .mul => x *% y,
                else => comptime unreachable,
            });
        } else if (o.bothFloat()) {
            @setFloatMode(.strict);
            regs.setFloat(a, floatBin(base, @bitCast(o.lb()), @bitCast(o.rb())));
        } else if (o.bothNumber()) {
            @setFloatMode(.strict);
            regs.setFloat(a, floatBin(base, o.lhsFloat(), o.rhsFloat()));
        } else {
            return false;
        }
        return true;
    }

    inline fn floatBin(comptime base: bytecode.OpCode, x: f64, y: f64) f64 {
        @setFloatMode(.strict);
        return switch (base) {
            .add => x + y,
            .sub => x - y,
            .mul => x * y,
            else => comptime unreachable,
        };
    }

    /// The numeric-`for` step shared by `for_loop` and `jfor_loop`, over
    /// `R[a..a+3) = (idx, limit, step)`: `idx += step`, written back, then the
    /// limit test in the step's direction. Returns whether the loop goes on.
    /// An int index with an int step, or a float index with a float step,
    /// computes on the raw lanes with exactly `arith`'s semantics: the float
    /// add is strict, a limit of the other number type compares exactly
    /// (`compareNumeric`, as `arith.forWithin` does), and a NaN fails the test
    /// (`.unordered`). An int add that overflows ends the loop, as in Lua 5.4:
    /// the true sum is past every int, so past an int limit and past the int
    /// Lua 5.4 clips a float limit to (the wrapped sum is written back,
    /// unread). Any other mix takes `arith`.
    /// `forLoopStep` for an int index and step (with either limit) or an
    /// all-float (index, limit, step): whether the loop goes on, or null with
    /// nothing written for any other shape.
    inline fn forLoopLanes(regs: RegWindow, a: usize) ?bool {
        const ti = regs.tagAt(a);
        const tl = regs.tagAt(a + 1);
        if (ti != regs.tagAt(a + 2)) return null;
        if (ti == tl) {
            if (ti == .int) {
                const step: i64 = @bitCast(regs.bitsAt(a + 2));
                const sum = @addWithOverflow(@as(i64, @bitCast(regs.bitsAt(a))), step);
                const idx: i64 = sum[0];
                regs.setInt(a, idx);
                if (sum[1] != 0) return false;
                const limit: i64 = @bitCast(regs.bitsAt(a + 1));
                return if (step > 0) idx <= limit else limit <= idx;
            }
            if (ti == .float) {
                @setFloatMode(.strict);
                const step: f64 = @bitCast(regs.bitsAt(a + 2));
                const idx: f64 = @as(f64, @bitCast(regs.bitsAt(a))) + step;
                regs.setFloat(a, idx);
                const limit: f64 = @bitCast(regs.bitsAt(a + 1));
                return if (step > 0) idx <= limit else limit <= idx;
            }
            return null;
        }
        if (ti == .int and tl == .float) {
            // `for i = 1, n / 2`: an int loop with a float limit.
            const step: i64 = @bitCast(regs.bitsAt(a + 2));
            const sum = @addWithOverflow(@as(i64, @bitCast(regs.bitsAt(a))), step);
            const idx: i64 = sum[0];
            regs.setInt(a, idx);
            if (sum[1] != 0) return false;
            const o = value.compareNumeric(Value.int(idx), Value.float(@bitCast(regs.bitsAt(a + 1))));
            return if (step > 0) o == .lt or o == .eq else o == .gt or o == .eq;
        }
        return null;
    }

    inline fn forLoopStep(regs: RegWindow, a: usize) Error!bool {
        const ti = regs.tagAt(a);
        const tl = regs.tagAt(a + 1);
        const ts = regs.tagAt(a + 2);
        if (ti == .int and ts == .int and (tl == .int or tl == .float)) {
            const step: i64 = @bitCast(regs.bitsAt(a + 2));
            const sum = @addWithOverflow(@as(i64, @bitCast(regs.bitsAt(a))), step);
            const idx: i64 = sum[0];
            regs.setInt(a, idx);
            if (sum[1] != 0) return false;
            if (tl == .int) {
                const limit: i64 = @bitCast(regs.bitsAt(a + 1));
                return if (step > 0) idx <= limit else limit <= idx;
            }
            // `for i = 1, n / 2`: an int loop with a float limit.
            const o = value.compareNumeric(Value.int(idx), Value.float(@bitCast(regs.bitsAt(a + 1))));
            return if (step > 0) o == .lt or o == .eq else o == .gt or o == .eq;
        }
        if (ti == .float and ts == .float and (tl == .float or tl == .int)) {
            @setFloatMode(.strict);
            const step: f64 = @bitCast(regs.bitsAt(a + 2));
            const idx: f64 = @as(f64, @bitCast(regs.bitsAt(a))) + step;
            regs.setFloat(a, idx);
            if (tl == .float) {
                const limit: f64 = @bitCast(regs.bitsAt(a + 1));
                return if (step > 0) idx <= limit else limit <= idx;
            }
            const o = value.compareNumeric(Value.float(idx), Value.int(@bitCast(regs.bitsAt(a + 1))));
            return if (step > 0) o == .lt or o == .eq else o == .gt or o == .eq;
        }
        return forLoopStepMixed(regs, a);
    }

    /// `forLoopStep`'s mixed-type remainder (a float index with an int step:
    /// `for_prep` makes the index a float whenever the step is one), kept out
    /// of line so the raw lanes above don't share a frame with the `arith`
    /// calls. The add can't overflow, as its result is a float.
    noinline fn forLoopStepMixed(regs: RegWindow, a: usize) Error!bool {
        regs.set(a, try arith.add(regs.get(a), regs.get(a + 2)));
        const limit = regs.get(a + 1);
        if (!limit.isNumber()) return Error.TypeError;
        return arith.forWithin(regs.get(a), limit, regs.get(a + 2));
    }

    /// Wrap a raw binary arithmetic/bitwise result: on `TypeError` (an operand
    /// the operator doesn't accept) fall back to the binary metamethod `name`;
    /// any other arith error (e.g. `DivisionByZero`) propagates unchanged.
    /// Null when a handler's frame was pushed (`metaCall`).
    fn arithMeta(self: *Vm, raw: arith.Error!Value, name: Value, a: Value, b: Value) Error!?Value {
        return raw catch |e| switch (e) {
            error.TypeError => return self.binMeta(name, a, b, Error.TypeError),
            else => |other| return other,
        };
    }

    /// Wrap a raw unary arithmetic/bitwise result (`__unm`/`__bnot`).
    fn unArithMeta(self: *Vm, raw: arith.Error!Value, name: Value, v: Value) Error!?Value {
        return raw catch |e| switch (e) {
            error.TypeError => return self.unMeta(name, v, Error.TypeError),
            else => |other| return other,
        };
    }

    /// `a < b` / `a <= b` with `__lt`/`__le` fallback. Raw comparison faults with
    /// `TypeError` exactly when the operands aren't both numbers (or both
    /// strings) — which is when Lua consults the metamethod. The handler's result
    /// is taken for its truthiness (`finishOp` takes it there for a handler
    /// that got a frame, when this returns null).
    fn compareMeta(self: *Vm, comptime op: enum { lt, le }, a: Value, b: Value) Error!?bool {
        const raw = switch (op) {
            .lt => arith.lt(a, b),
            .le => arith.le(a, b),
        };
        return raw catch |e| switch (e) {
            error.TypeError => {
                const name = switch (op) {
                    .lt => self.mm.lt,
                    .le => self.mm.le,
                };
                const r = (try self.binMeta(name, a, b, Error.TypeError)) orelse return null;
                return r.isTruthy();
            },
            else => |other| return other,
        };
    }

    /// `a == b` with `__eq` fallback. Raw/primitive equality (`arith.eq`, which
    /// includes table identity) wins first. `__eq` is consulted **only** when
    /// both operands are tables and raw-unequal (Lua restricts it to same-type
    /// table/userdata pairs; mahina has only tables). The handler result is taken
    /// for truthiness.
    /// Null when a handler's frame was pushed (`metaCall`).
    fn valuesEqual(self: *Vm, a: Value, b: Value) Error!?bool {
        if (arith.eq(a, b)) return true;
        if (a.isHeap() and a.heapType() == .table and b.isHeap() and b.heapType() == .table) {
            var handler = self.metamethod(a, self.mm.eq);
            if (handler.isNil()) handler = self.metamethod(b, self.mm.eq);
            if (!handler.isNil()) {
                const r = (try self.metaCall(handler, &.{ a, b }, 0)) orelse return null;
                return r.isTruthy();
            }
        }
        return false;
    }

    /// `#v` with `__len` fallback. A table with a `__len` metamethod calls it
    /// (`handler(t, t)` → first result, as 5.4's `luaV_objlen`); otherwise a table yields its raw border
    /// length and a string its byte length (`lenOf`). A non-table/non-string with
    /// no metamethod faults (`TypeError`, located).
    /// Null when a handler's frame was pushed (`metaCall`).
    fn lenValue(self: *Vm, v: Value) Error!?Value {
        if (v.isHeap() and v.heapType() == .table) {
            const handler = self.metamethod(v, self.mm.len);
            if (!handler.isNil()) return self.metaCall(handler, &.{ v, v }, 0);
        }
        return try lenOf(v);
    }

    /// The `__tostring` rendering of `v`, or `null` when `v` has no `__tostring`
    /// (the caller then applies the default rendering). The handler must return a
    /// string — Lua raises "'__tostring' must return a string" otherwise, which
    /// we surface as `TypeError`.
    pub fn metaToString(self: *Vm, v: Value) Error!?Value {
        const handler = self.metamethod(v, self.mm.tostring);
        if (handler.isNil()) return null;
        return try self.callToString(handler, v);
    }

    /// `v`'s `__tostring`, or nil. A Lua function (`isLuaFunction`) is what a
    /// resumable native (`tostring`, `print`) calls from an activation (doc 68
    /// §7.5); any other handler is called in place with `callToString`.
    pub fn tostringHandler(self: *Vm, v: Value) Value {
        return self.metamethod(v, self.mm.tostring);
    }

    /// `handler(v)` called in place, as the string it answers.
    pub fn callToString(self: *Vm, handler: Value, v: Value) Error!Value {
        return self.tostringAnswer(try self.callMeta(handler, &.{v}));
    }

    /// What a `__tostring` handler returned, as a string: a string is itself,
    /// a number is converted (as `luaL_tolstring` does), anything else raises.
    pub fn tostringAnswer(self: *Vm, r: Value) Error!Value {
        if (r.isHeap() and r.heapType() == .string) return r;
        if (r.isNumber()) {
            var buf: [64]u8 = undefined;
            return try self.heap.internValue(coerceConcat(r, &buf) catch unreachable);
        }
        return self.raiseLocatedError("'__tostring' must return a string", 1);
    }

    /// Upper bound on `__index`/`__newindex` table-chain hops before we declare a
    /// loop. Deterministic and generous — real inheritance chains are a handful
    /// deep; this only fires on a (meta)table cycle, which would otherwise hang.
    const max_metatable_chain = 2000;

    /// `container[key]` with `__index` dispatch. A present (non-nil) raw field is
    /// returned directly (metatable irrelevant — Lua only consults `__index` for
    /// an *absent* key). Otherwise:
    ///   - no metatable / no `__index` → a table yields `nil`; a non-indexable
    ///     value faults (`TypeError`, located by `describeFault`).
    ///   - `__index` is a table → repeat the raw-or-meta lookup on it (chained,
    ///     bounded by `max_metatable_chain`).
    ///   - `__index` is any other value (a function, typically) → call it as
    ///     `handler(container, key)` and return its first result.
    // ===================================================================
    // Fused two-level index (doc 14) — the grid gate.
    //
    // `a[i][j]` / `a[i][j]=v` compile to single `get_index2`/`set_index2` ops. On a
    // flattened grid these read/write the flat cell *directly* (never minting a
    // `row_view`); on a plain nested table they fall back to two ordinary index
    // steps. A store may inflate a homogeneous-numeric `a` into a grid, and grows
    // the grid (stride / cell lane) on overflow rather than deflating — only a
    // genuine type change deflates (Bart's escape model, 2026-06-26).
    // ===================================================================

    /// `R[a] = container[key1][key2]`. Grid → direct cell read; else two index steps.
    pub fn fusedGet(self: *Vm, container: Value, key1: Value, key2: Value) Error!Value {
        if (container.isHeap() and container.heapType() == .table) {
            const t = table.Table.fromHeader(container.asHeap());
            if (t.array.isGrid()) return self.gridCellGet(t, key1, key2);
        }
        const mid = try self.indexGet(container, key1);
        return self.indexGet(mid, key2);
    }

    /// `fusedGet` for the top frame's instruction. Null when a functional
    /// `__index` got a frame (`metaCall`): phase 0 for the first step, whose
    /// return `finishOp` takes on to the second, phase 1 for the second.
    fn fusedGetOp(self: *Vm, container: Value, key1: Value, key2: Value) Error!?Value {
        if (container.isHeap() and container.heapType() == .table) {
            const t = table.Table.fromHeader(container.asHeap());
            if (t.array.isGrid()) return try self.gridCellGet(t, key1, key2);
        }
        const mid = (try self.indexGetOp(container, key1, 0)) orelse return null;
        return self.indexGetOp(mid, key2, 1) catch |e| return self.fusedSecondFault(mid, key2, false, e);
    }

    /// Read grid cell `t[i][j]` faithfully, reproducing the nested-table semantics
    /// so no deflation is needed on the read path: an in-range row with an
    /// in-stride present int column yields the cell; an in-range row with any other
    /// inner key yields `nil` (a numeric row holds only its cells); an out-of-range
    /// or non-integer outer key means `t[i]` is `nil`, so indexing it faults exactly
    /// like the unfused `nil[j]` ("attempt to index a nil value").
    fn gridCellGet(self: *Vm, t: *table.Table, key1: Value, key2: Value) Error!Value {
        const k1 = table.normalizeKey(key1);
        if (k1.isInt()) {
            const i = k1.asInt();
            if (i >= 1 and i <= @as(i64, @intCast(t.array.gridRows()))) {
                const k2 = table.normalizeKey(key2);
                if (k2.isInt()) {
                    const j = k2.asInt();
                    if (j >= 1 and j <= @as(i64, @intCast(t.array.stride)))
                        return t.array.gridGet(@intCast(i - 1), @intCast(j - 1));
                }
                return Value.nil(); // inner miss on a numeric row ⇒ nil
            }
        }
        // Outer miss: `t[i]` is nil (a grid only holds rows 1..rows). Index the nil
        // exactly as the unfused two-step would — same "index a nil value" fault.
        return self.indexGet(Value.nil(), key2);
    }

    /// `container[key1][key2] = val`. On a grid (or a freshly inflated one) stores
    /// the cell directly, growing stride/lane on overflow; a store that can't be a
    /// grid cell (type change, non-int key, out-of-range row) deflates and retries
    /// as a nested store. On a plain table, attempts inflation first, else two steps.
    pub fn fusedStore(self: *Vm, container: Value, key1: Value, key2: Value, val: Value) Error!void {
        const c = (try self.fusedStoreGrid(container, key1, key2, val)) orelse return;
        const mid = try self.indexGet(c, key1);
        try self.indexSet(mid, key2, val);
    }

    /// `fusedStore` for the top frame's instruction. Null when a functional
    /// `__index` (phase 0) or `__newindex` (phase 1) got a frame
    /// (`metaCall`).
    fn fusedStoreOp(self: *Vm, container: Value, key1: Value, key2: Value, val: Value) Error!?void {
        const c = (try self.fusedStoreGrid(container, key1, key2, val)) orelse return {};
        const mid = (try self.indexGetOp(c, key1, 0)) orelse return null;
        return self.indexSetOp(mid, key2, val, 1) catch |e| return self.fusedSecondFault(mid, key2, true, e);
    }

    /// A fused op's second step raised `e` on `mid`. For a fault of the
    /// lookup itself, keep what `describeFault` would have probed had a
    /// register held `mid` (`Vm.fused_fault`). An error a native handler
    /// raised probes as `.unknown` and keeps nothing. On the error path
    /// only.
    fn fusedSecondFault(self: *Vm, mid: Value, key2: Value, comptime store: bool, e: Error) Error {
        if (e != Error.TypeError or self.depth == 0) return e;
        const call_seq = self.frames[self.depth - 1].call_seq;
        switch (self.probeIndex(mid, key2, store)) {
            .not_indexable => |n| self.fused_fault = .{ .call_seq = call_seq, .bad_key = null, .type_name = n.v.typeName() },
            .bad_key => |m| self.fused_fault = .{ .call_seq = call_seq, .bad_key = m, .type_name = "" },
            .found, .grid_row, .unknown => {},
        }
        return e;
    }

    /// `fusedStore`'s grid half: the cell store, null once done; else
    /// `container`, whose two-step store is the caller's.
    fn fusedStoreGrid(self: *Vm, container: Value, key1: Value, key2: Value, val: Value) Error!?Value {
        if (container.isHeap() and container.heapType() == .table) {
            const t = table.Table.fromHeader(container.asHeap());
            // Inflation trigger (Phase 4b): a homogeneous-numeric nested table
            // becomes a grid on the first fused store; `no_grid` makes the (≤ O(cells))
            // scan fire at most once per table. The globals table never
            // qualifies: global stores (`set_global`, the C API) write it raw,
            // and a grid takes no raw store (Table.set).
            if (!t.array.isGrid() and !t.no_grid) {
                if (t == self.globals or !self.heap.inflateToGrid(t)) t.no_grid = true;
            }
            if (t.array.isGrid()) {
                if (try self.gridCellStore(t, key1, key2, val)) return null;
                // Could not stay a grid cell: the grid was deflated; fall through to
                // the nested store on the now-real row.
            }
        }
        return container;
    }

    /// Store grid cell `t[i][j] = val`, returning `true` once stored in-grid. Grows
    /// the stride and/or widens the cell lane (geometrically) when the in-family
    /// store overflows the current shape. Returns `false` after deflating the grid
    /// when the store can't be a grid cell — a non-int key, an out-of-range row, or
    /// a value whose numeric family differs from the cell lane (int↔float) or which
    /// is non-numeric — leaving the caller to do an ordinary nested store.
    fn gridCellStore(self: *Vm, t: *table.Table, key1: Value, key2: Value, val: Value) Error!bool {
        const k1 = table.normalizeKey(key1);
        const k2 = table.normalizeKey(key2);
        if (k1.isInt() and k2.isInt()) {
            const i = k1.asInt();
            const j = k2.asInt();
            if (i >= 1 and i <= @as(i64, @intCast(t.array.gridRows())) and j >= 1) {
                const row: usize = @intCast(i - 1);
                const col: usize = @intCast(j - 1);
                if (val.isNil()) {
                    // A nil store clears a cell; past the stride it is already absent
                    // (no-op, no growth — matches `row[j]=nil` for an unset key).
                    if (j <= @as(i64, @intCast(t.array.stride))) t.array.gridSet(row, col, val);
                    return true;
                }
                // Same numeric family as the cell lane? f64 grid ↔ float; int grid ↔ int.
                const same_family = if (t.array.grid_elem == .f64) val.isFloat() else val.isInt();
                if (same_family) {
                    if (j > @as(i64, @intCast(t.array.stride)))
                        try t.array.gridGrowStride(self.gpa, col + 1);
                    if (!array.ArrayPart.laneFits(t.array.grid_elem, val)) {
                        // Same family but wider int ⇒ climb the cell lane ladder.
                        const target = array.ArrayPart.gridWidenTargetForInt(t.array.grid_elem, val).?;
                        try t.array.gridWidenElem(self.gpa, target);
                    }
                    t.array.gridSet(row, col, val);
                    return true;
                }
                // Family mismatch (float into int grid, int into f64 grid) ⇒ deflate.
            }
        }
        try self.heap.deflateGrid(t);
        return false;
    }

    /// `indexGet` of heap key `key` on table `first`, for as long as every
    /// step is a raw probe: the value along the `__index` chain of tables,
    /// or null when the chain reaches what only `indexGet` handles (a grid,
    /// which it deflates; a functional `__index`; a chain of
    /// `max_metatable_chain` hops, where it raises). A heap key lives only in
    /// a hash part, and a metatable's `__index` is a raw read, so the answer
    /// is `indexGet`'s. Calls nothing, so `get_index` keeps it inline.
    inline fn heapKeyChainGet(self: *Vm, first: *table.Table, key: Value) ?Value {
        var t = first;
        var hops: usize = 0;
        while (hops < max_metatable_chain) : (hops += 1) {
            if (t.array.isGrid()) return null;
            if (t.hash.liveHeapNode(key)) |n| return n.value;
            const mt = t.metatable orelse return Value.nil();
            const handler = (mt.hash.liveHeapNode(self.mm.index) orelse return Value.nil()).value;
            if (!(handler.isHeap() and handler.heapType() == .table)) return null;
            t = table.Table.fromHeader(handler.asHeap());
        }
        return null;
    }

    pub fn indexGet(self: *Vm, container: Value, key: Value) Error!Value {
        return switch (try self.indexResolve(container, key)) {
            .value => |v| v,
            .call => |c| self.callMeta(c.handler, &.{ c.receiver, key }),
        };
    }

    /// `indexGet` for the top frame's instruction: null when a functional
    /// `__index` got a frame (`metaCall`).
    fn indexGetOp(self: *Vm, container: Value, key: Value, phase: u1) Error!?Value {
        return switch (try self.indexResolve(container, key)) {
            .value => |v| v,
            .call => |c| self.metaCall(c.handler, &.{ c.receiver, key }, phase),
        };
    }

    /// A metamethod `indexResolve`/`newindexResolve` found to call: a
    /// function `handler`, called with `receiver` (the value whose
    /// metatable holds it) first.
    const MetaCallee = struct { handler: Value, receiver: Value };

    /// Where `container[key]` leads, Lua's `luaV_finishget` loop: the value,
    /// or a functional `__index` to call as `handler(receiver, key)`.
    const IndexStep = union(enum) { value: Value, call: MetaCallee };

    fn indexResolve(self: *Vm, container: Value, key: Value) Error!IndexStep {
        var cur = container;
        var hops: usize = 0;
        while (true) : (hops += 1) {
            if (hops >= max_metatable_chain) return Error.MetatableChainLoop;
            // A `row_view` (transient grid row, doc 14) has no metatable and no
            // hash part: `row[j]` forwards straight into the parent grid's flat
            // cells. (An *outer* grid `t[i]` already minted this handle via
            // `Table.getInt`; this is the *inner* index.)
            if (cur.isRowView()) return .{ .value = table.Table.rowViewGet(cur, key) };
            // Raw read when `cur` is a table; a present field short-circuits.
            if (cur.isHeap() and cur.heapType() == .table) {
                // Gate (doc 14, Phase 4c): a grid is touched *only* by the fused
                // `get_index2`/`set_index2` ops (which read cells directly). Any
                // other outer access — a bare `a[i]`, a metamethod chain, a library
                // call — deflates first, so a `row_view` never escapes into a
                // register/heap slot (the swap/identity hazard). Deflation restores
                // byte-identical nested tables, so the read below is then ordinary.
                {
                    const t0 = table.Table.fromHeader(cur.asHeap());
                    if (t0.array.isGrid()) try self.heap.deflateGrid(t0);
                }
                const raw = table.Table.fromHeader(cur.asHeap()).get(key);
                if (!raw.isNil()) return .{ .value = raw };
            }
            const handler = self.metamethod(cur, self.mm.index);
            if (handler.isNil()) {
                // No `__index`: an absent table key is `nil`; a non-table here is
                // the original "attempt to index a <type> value" fault.
                if (cur.isHeap() and cur.heapType() == .table) return .{ .value = Value.nil() };
                return Error.TypeError;
            }
            // Lua's `luaV_finishget`: a function is called; anything else
            // is indexed in turn (a table's raw slot, or its own `__index`).
            if (!isFunction(handler)) {
                cur = handler;
                continue;
            }
            // Functional `__index`: `handler(cur, key)` → first result.
            return .{ .call = .{ .handler = handler, .receiver = cur } };
        }
    }

    /// `container[key] = val` with `__newindex` dispatch. A raw-present key is a
    /// raw store (metatable irrelevant — `__newindex` fires only for an *absent*
    /// key). Otherwise:
    ///   - no metatable / no `__newindex` → raw set (creates the key); a
    ///     non-indexable value faults (`TypeError`).
    ///   - `__newindex` is a function → call it as
    ///     `handler(container, key, val)` (no result).
    ///   - `__newindex` is any other value → repeat the set on it (chained,
    ///     bounded), as Lua does: a table's raw slot, else its own
    ///     `__newindex`, else the fault.
    /// A raw store into a frozen table raises `ReadonlyTable` (doc 76 §5.1).
    /// As Luau's `luaV_settable`, only a store that would assign checks it:
    /// an absent key with a `__newindex` dispatches.
    pub fn indexSet(self: *Vm, container: Value, key: Value, val: Value) Error!void {
        const c = (try self.newindexResolve(container, key, val)) orelse return;
        _ = try self.callMeta(c.handler, &.{ c.receiver, key, val });
    }

    /// `indexSet` for the top frame's instruction: null when a functional
    /// `__newindex` got a frame (`metaCall`).
    fn indexSetOp(self: *Vm, container: Value, key: Value, val: Value, phase: u1) Error!?void {
        const c = (try self.newindexResolve(container, key, val)) orelse return {};
        _ = (try self.metaCall(c.handler, &.{ c.receiver, key, val }, phase)) orelse return null;
        return {};
    }

    /// `indexSet` up to the call, Lua's `luaV_finishset` loop: stores and
    /// returns null, or returns the functional `__newindex` to call as
    /// `handler(receiver, key, val)`.
    fn newindexResolve(self: *Vm, container: Value, key: Value, val: Value) Error!?MetaCallee {
        var cur = container;
        var hops: usize = 0;
        while (true) : (hops += 1) {
            if (hops >= max_metatable_chain) return Error.MetatableChainLoop;
            // Inner store into a grid row: `row[j] = v` forwards into the parent
            // grid's flat cells when it fits (int key, in-stride, value fits the
            // cell lane). A store that can't stay in the grid (non-int key,
            // past-stride index, wider value) means the row must deflate to a real
            // table — Phase 5; not yet implemented. (doc 14.)
            if (cur.isRowView()) {
                if (table.Table.rowViewSet(cur, key, val)) {
                    self.heap.writeBarrier(cur.rowViewParent(), val); // no-op until Phase 4
                    return null;
                }
                // A store that can't stay in the row's grid cells: deflate the
                // parent grid and retry the store on the now-real row table. Under
                // the gate a `row_view` only reaches here via a hand-built grid
                // (tests); the runtime fused path never mints one. (doc 14.)
                const parent = table.Table.fromHeader(cur.rowViewParent());
                const row_idx = cur.rowViewRow();
                try self.heap.deflateGrid(parent);
                cur = parent.getInt(@as(i64, @intCast(row_idx)) + 1); // the real row table now
                continue;
            }
            if (cur.isHeap() and cur.heapType() == .table) {
                const t = table.Table.fromHeader(cur.asHeap());
                // Gate (doc 14, Phase 4c): a bare outer store `t[i] = v` on a grid
                // (row reassignment / a structural change) deflates first, then the
                // store proceeds on the nested table below. Only the fused
                // `set_index2` path stores grid cells; everything else deflates, so a
                // `row_view` never escapes.
                if (t.array.isGrid()) try self.heap.deflateGrid(t);
                // A present (non-nil) raw key bypasses `__newindex`. With no
                // metatable there is no `__newindex` at all, so the presence probe
                // is pure waste — both branches below just raw-store. Short-circuit
                // it (the `or` skips `t.get`) so a plain `t[i] = v` never pays a
                // redundant `Table.get` per store on the hot array-build path.
                if (t.metatable == null or !t.get(key).isNil()) {
                    if (t.isReadonly()) return Error.ReadonlyTable;
                    try t.set(self.gpa, key, val);
                    self.heap.writeBarrier(&t.header, val); // no-op until Phase 4
                    return null;
                }
                const handler = self.metamethod(cur, self.mm.newindex);
                if (handler.isNil()) {
                    // No `__newindex`: a plain raw store that creates the key.
                    if (t.isReadonly()) return Error.ReadonlyTable;
                    try t.set(self.gpa, key, val);
                    self.heap.writeBarrier(&t.header, val); // no-op until Phase 4
                    return null;
                }
                // As `luaV_finishset`: only a function is called.
                if (!isFunction(handler)) {
                    cur = handler; // chain the set into the `__newindex` value
                    continue;
                }
                return .{ .handler = handler, .receiver = cur };
            }
            // `cur` is not a table: only a `__newindex` can rescue it.
            const handler = self.metamethod(cur, self.mm.newindex);
            if (handler.isNil()) return Error.TypeError;
            if (!isFunction(handler)) {
                cur = handler;
                continue;
            }
            return .{ .handler = handler, .receiver = cur };
        }
    }

    /// Instantiate a closure for `child_proto`, filling each upvalue cell per the
    /// proto's capture plan: either capture a local of the *enclosing* frame (an
    /// open cell pointing into `stack[base + index]`) or inherit one of the
    /// enclosing closure's own upvalues.
    fn makeClosure(self: *Vm, parent: *const Closure, child_proto: *const Proto, base: usize) Error!*Closure {
        const cl = try self.heap.newClosure(child_proto, child_proto.upvalues.len);
        for (child_proto.upvalues, 0..) |desc, i| {
            cl.upvalues[i] = if (desc.in_stack)
                try self.captureUpvalue(base + desc.index)
            else
                parent.upvalues[desc.index];
        }
        return cl;
    }

    /// Find-or-create the open upvalue for stack slot `index`. Two closures
    /// capturing the same live variable thereby share one cell (so a write
    /// through one is seen through the other). A capture is a slot of the
    /// running frame, the top of the stack, so the slot-ordered list is
    /// searched from its end and only that frame's cells are visited
    /// (LuaJIT's `lj_func_finduv`).
    fn captureUpvalue(self: *Vm, index: usize) Error!*function.Upvalue {
        const items = self.open_upvalues.items;
        var k = items.len;
        while (k > 0 and items[k - 1].index >= index) : (k -= 1) {
            if (items[k - 1].index == index) return items[k - 1].cell;
        }
        const cell = try self.heap.newUpvalue(index, &self.tags[index], &self.payloads[index]);
        if (self.current) |t| cell.owner = &t.header;
        try self.appendOpenUpvalue(index, cell);
        return cell;
    }

    /// Doc 54 P1: the ONLY insertion into `open_upvalues`, which owns its
    /// order and the ceiling. The list is kept ascending by slot, so the cell
    /// goes in after every lower slot. A capture lands at or near the end,
    /// past the running frame's higher slots only; the keyframe restorer
    /// inserts in any order. Pub for that restorer and for tests;
    /// `captureUpvalue` routes through here too. One cell per slot.
    pub fn appendOpenUpvalue(self: *Vm, index: usize, cell: *function.Upvalue) std.mem.Allocator.Error!void {
        const items = self.open_upvalues.items;
        var at = items.len;
        while (at > 0 and items[at - 1].index > index) at -= 1;
        std.debug.assert(at == 0 or items[at - 1].index != index);
        try self.open_upvalues.insert(self.gpa, at, .{ .index = index, .cell = cell });
        self.open_upvalue_ceiling = self.open_upvalues.getLast().index + 1;
    }

    /// Doc 54 P1: the ONLY wholesale clear of `open_upvalues` (tests) — the
    /// ceiling resets with the list, keeping the pair coherent.
    pub fn clearOpenUpvalues(self: *Vm) void {
        self.open_upvalues.clearRetainingCapacity();
        self.open_upvalue_ceiling = 0;
    }

    /// Close (detach) every open upvalue whose slot index is `>= from`: snapshot
    /// the live value into the cell and drop it from the open list. Called when a
    /// scope's registers (or a whole frame) are about to be freed — including the
    /// protected-call error unwind (`stdlib/errors.zig`), which discards the
    /// faulting frames' registers and so must close their upvalues (otherwise an
    /// escaped closure's cell stays open over a slot above the restored
    /// `stack_top`, which the GC root scan no longer covers — a dangling value).
    /// The list is slot-ordered, so those cells are its suffix: the cost is
    /// the cells closed, and one compare when there are none (every return
    /// from a frame without captured locals), not the open cells of the whole
    /// stack (LuaJIT's `lj_func_closeuv`).
    pub fn closeUpvaluesFrom(self: *Vm, from: usize) void {
        if (self.open_upvalue_ceiling <= from) return;
        const list = &self.open_upvalues;
        while (list.items.len > 0 and list.items[list.items.len - 1].index >= from) {
            const ou = list.pop().?;
            // Snapshot the live slot value into the cell (the VM owns the stack).
            ou.cell.closeWith(self.regGet(ou.index));
        }
        // Doc 54 P1: the ceiling stays exact, the last cell's slot plus one
        // (0 when none is open).
        self.open_upvalue_ceiling = if (list.items.len > 0) list.getLast().index + 1 else 0;
    }

    /// Place a single native result at `regs[a]` (absolute `stack[base + a]`) and
    /// record `reg_top` for the adjacent consumer — the `all_results` path for an
    /// effect or pure-single native (e.g. `print(clock())`). One result, so the
    /// live top is just past it.
    fn stampSingleResult(self: *Vm, base: usize, a: usize, result: Value) void {
        std.debug.assert(!self.reg_top_pending); // exactly one producer pending at a time
        self.regSet(base + a, result);
        self.reg_top = base + a + 1;
        self.reg_top_pending = true;
    }
};

/// Place a single native result into the caller's window: the value into the
/// first wanted slot, `nil` into the rest. Shared by the effect and pure-single
/// native paths. `nwanted == 0` discards the result (statement-context call).
fn writeSingleResult(regs: RegWindow, a: usize, nwanted: usize, result: Value) void {
    var k: usize = 0;
    while (k < nwanted) : (k += 1) regs.set(a + k, if (k == 0) result else Value.nil());
}

/// Doc 70: the tier-0 fast bodies. `R[first..first+nargs)` are the call's
/// arguments. Each body returns its single result for the argument shapes it
/// takes, or null to hand the call to the native itself — every error shape
/// is null, so the native raises it. Bodies compute through the same cores as
/// their natives (`stdmath.floorOf`, `Table.get`, …), and none allocates,
/// raises or re-enters the VM.
pub inline fn fastResult(vm: *const Vm, fast: function.FastBuiltin, regs: RegWindow, first: usize, nargs: usize) ?Value {
    // Every fast function wants an argument; the native raises its absence.
    if (nargs == 0) return null;
    const x = regs.get(first);
    switch (fast) {
        .type => {
            // Nil only in a bare VM, which interns on the slow path.
            const tv = vm.type_names[@backingInt(x.typeNameId())];
            return if (tv.isNil()) null else tv;
        },
        .floor => return if (x.isNumber()) stdmath.floorOf(x) else null,
        .ceil => return if (x.isNumber()) stdmath.ceilOf(x) else null,
        .sqrt => return if (x.isNumber()) stdmath.sqrtOf(x) else null,
        .abs => return if (x.isNumber()) stdmath.absOf(x) else null,
        inline .max, .min => |which| {
            if (!x.isNumber()) return null;
            var best = x;
            var i: usize = 1;
            while (i < nargs) : (i += 1) {
                // Null for a mixed pair too: the native orders it exactly.
                best = stdmath.pickExtremumSameType(which == .max, best, regs.get(first + i)) orelse return null;
            }
            return best;
        },
        .select => return if (stdbasic.isHashSelector(x)) Value.int(@intCast(nargs - 1)) else null,
        .rawequal => return if (nargs >= 2) Value.boolean(x.eql(regs.get(first + 1))) else null,
        .rawget => {
            if (!x.isHeap() or x.heapType() != .table) return null;
            const t = table.Table.fromHeader(x.asHeap());
            // A grid deflates first (doc 14), which allocates: the native's.
            if (t.array.isGrid() or nargs < 2) return null;
            return t.get(regs.get(first + 1));
        },
        .rawlen => {
            if (!x.isHeap()) return null;
            return switch (x.heapType()) {
                .string => Value.int(@intCast(string.String.fromHeader(x.asHeap()).len)),
                .table => Value.int(table.Table.fromHeader(x.asHeap()).length()),
                else => null,
            };
        },
        .len => {
            if (!x.isHeap() or x.heapType() != .string) return null;
            return Value.int(@intCast(string.String.fromHeader(x.asHeap()).cpLen()));
        },
        // Out of line: inlined, the parser's register pressure lands on
        // every other body's path through `opCallFast`. A base call is the
        // native's, which checks its arguments.
        .tonumber => {
            if (nargs >= 2 and !regs.get(first + 1).isNil()) return null;
            return @call(.never_inline, arith.toNumber, .{ x, null });
        },
        .math_type => {
            if (!x.isNumber()) return Value.nil();
            // Nil only in a bare VM, which interns on the slow path.
            const tv = vm.subtype_names[@intFromBool(x.isFloat())];
            return if (tv.isNil()) null else tv;
        },
    }
}

/// Remaining iterations a numeric-`for` will still execute from its current
/// state, *including* the iteration whose back-edge we are on:
/// `(limit - idx)/step + 1`, clamped to `[0, u64max]`. `idx/limit/step` are
/// `R[a]/R[a+1]/R[a+2]` of the just-executed `for_loop`.
///
/// Used only as a heuristic gate on trace *entry* (see the dispatch back-edge
/// handler): a numeric-for whose remaining trip count is tiny is cheaper to run
/// on tier-0 than to enter a native trace for, and — more importantly — declining
/// to enter means no `onSideExit` penalty, so a loop that is profitable for some
/// strides (many iterations) and trivial for others (a handful) never gates its
/// shared anchor on the trivial runs. The exact value never affects correctness
/// (tier-0 and the trace are equivalent), only whether entry is worth it, so the
/// int path (exact, the common case) and the float fallback need only agree
/// monotonically around the threshold. Computed in `i128`/`f64` to avoid overflow
/// on extreme bounds.
fn forRemainingTrips(idx: Value, limit: Value, step: Value) u64 {
    const cap = std.math.maxInt(u64);
    if (idx.isInt() and limit.isInt() and step.isInt()) {
        const s: i128 = step.asInt();
        if (s == 0) return cap; // degenerate (Lua would error); don't gate
        const diff: i128 = @as(i128, limit.asInt()) - @as(i128, idx.asInt());
        // For descending loops `diff` and `s` are both negative, so `@divFloor`
        // still yields the correct non-negative quotient.
        const cnt: i128 = @divFloor(diff, s) + 1;
        if (cnt <= 0) return 0;
        if (cnt >= cap) return cap;
        return @intCast(cnt);
    }
    const s = step.toFloat();
    if (s == 0) return cap;
    const rem = (limit.toFloat() - idx.toFloat()) / s; // negative if past the end
    if (!(rem >= 0)) return 0; // also catches NaN
    if (rem >= @as(f64, @floatFromInt(cap - 1))) return cap;
    return @as(u64, @intFromFloat(@floor(rem))) + 1;
}

/// Narrow a native's `anyerror` back into the interpreter's error set. Known
/// runtime errors map across; anything else is surfaced as a `HostError`.
pub fn narrowError(e: anyerror) Error {
    return switch (e) {
        error.OutOfMemory => Error.OutOfMemory,
        error.LuaError => Error.LuaError,
        error.TypeError => Error.TypeError,
        error.DivisionByZero => Error.DivisionByZero,
        error.StackOverflow => Error.StackOverflow,
        error.Unimplemented => Error.Unimplemented,
        error.ClockUnavailable => Error.ClockUnavailable,
        error.EffectLogExhausted => Error.EffectLogExhausted,
        error.EffectKindMismatch => Error.EffectKindMismatch,
        // `upper`/`lower` pin the `unicode_version` effect from inside their
        // native, so a replay version mismatch narrows here — and must stay fatal
        // (not fall through to the catchable `HostError`).
        error.UnicodeVersionMismatch => Error.UnicodeVersionMismatch,
        error.EffectLogLimit => Error.EffectLogLimit,
        error.IoErrorModeMismatch => Error.IoErrorModeMismatch,
        error.ProcNotRecordable => Error.ProcNotRecordable,
        error.Exit => Error.Exit,
        error.Interrupted => Error.Interrupted,
        error.DebugTerminated => Error.DebugTerminated,
        error.DebugRewind => Error.DebugRewind,
        error.GuestCallRefused => Error.GuestCallRefused,
        else => Error.HostError,
    };
}

/// Which runtime errors `pcall`/`xpcall` may catch. The allowlist deliberately
/// EXCLUDES the determinism / replay-integrity faults: `OutOfMemory` (catching it
/// would let a program observe heap pressure, which varies with GC timing across
/// modes) and every effect-log error (`EffectLogExhausted`/`EffectKindMismatch`/
/// `*Unavailable`, whose catching would mask a replay divergence). `StackOverflow`
/// IS catchable — it is a deterministic function of call depth (identical across
/// all 8 modes) and Lua reports it as an ordinary catchable error. Exhaustive over
/// `Error` so a newly added tag forces an explicit catchable/not decision here.
pub fn catchable(e: Error) bool {
    return switch (e) {
        Error.LuaError,
        Error.TypeError,
        Error.DivisionByZero,
        Error.StackOverflow,
        Error.HostError,
        Error.Unimplemented,
        Error.MetatableChainLoop,
        Error.ForStepZero,
        Error.GlobalDefined,
        Error.NonClosable,
        Error.ReadonlyTable,
        => true,
        Error.OutOfMemory,
        Error.EffectLogExhausted,
        Error.EffectKindMismatch,
        Error.ClockUnavailable,
        Error.UnicodeVersionMismatch,
        Error.EffectLogLimit,
        Error.IoErrorModeMismatch,
        Error.PackageMapMismatch,
        Error.ProcNotRecordable,
        Error.Exit,
        Error.Interrupted,
        Error.DebugTerminated,
        Error.DebugRewind,
        Error.GuestCallRefused,
        // A top-level `run`/`start` contract violation — it can never surface inside
        // a `pcall`/`xpcall` (those don't re-enter top-level), so it is unreachable
        // here; classified not-catchable for completeness (doc 17, H-3 / 9-A(ii)).
        Error.DirtyTopLevelEntry,
        => false,
    };
}

/// Doc 66 P3: an arithmetic or bitwise instruction's operands in source
/// order, for fault rendering: a constant form's `K[c]` on its side.
fn arithOperandValues(proto: *const bytecode.Proto, regs: RegWindow, instr: Instr, shape: bytecode.ArithShape) [2]Value {
    return switch (shape) {
        .rr => .{ regs.get(instr.b), regs.get(instr.c) },
        .rk => .{ regs.get(instr.b), proto.constants[instr.c] },
        .kr => .{ proto.constants[instr.c], regs.get(instr.b) },
    };
}

/// For an arithmetic fault on `x op y`, the operand that wasn't a number (the
/// one to blame). Falls back to `x` if both are numbers (shouldn't happen — the
/// op only faults when one isn't).
fn firstNonNumber(x: Value, y: Value) Value {
    return if (!x.isNumber()) x else y;
}

/// The operand a bitwise op couldn't use: the first that is not an integer. A
/// float counts as non-integer here — mahina's bitwise ops require integer operands
/// and (deliberately) do not coerce even integral-valued floats.
fn firstNonInteger(x: Value, y: Value) Value {
    return if (!x.isInt()) x else y;
}

/// Message for a bitwise fault, Lua-5.4-shaped: a number operand that isn't an
/// integer "has no integer representation"; anything else is the wrong type for a
/// "bitwise operation". `bad` is the offending operand (`firstNonInteger`).
fn bitwiseFaultMessage(arena: std.mem.Allocator, bad: Value) std.mem.Allocator.Error![]const u8 {
    if (bad.isNumber()) return arena.dupe(u8, "number has no integer representation");
    return std.fmt.allocPrint(arena, "attempt to perform bitwise operation on a {s} value", .{bad.typeName()});
}

/// For a concatenation fault, the operand mahina's `concat` couldn't coerce —
/// anything that is neither a number nor a string.
fn firstNonConcatable(x: Value, y: Value) Value {
    return if (!concatable(x)) x else y;
}

fn concatable(v: Value) bool {
    return v.isNumber() or (v.isHeap() and v.heapType() == .string);
}

/// The `print` built-in — the canonical host-effect at the embedding boundary.
/// Writes its arguments tab-separated, newline-terminated, to stdout (`io.zig`,
/// the one churny-writer wrapper) and returns `nil`. In a later phase this is
/// where an effect is *recorded* for deterministic replay
/// (docs/design/02-determinism.md); for now it just performs it.
/// Run a nondeterministic-input effect through the record/replay boundary.
///   - `off`    — call it normally (default; no log touched).
///   - `record` — call it, append `{kind, result}` to the ordered `effect_log`.
///   - `replay` — do NOT call it (the host clock would differ); feed back the
///                next logged result in call order. A mismatch in length or kind
///                means the recording doesn't match this run.
/// The log is consumed strictly in call order — `clock()` has no inputs, so the
/// instruction stream re-executed on replay requests effects in the same order
/// they were recorded.
fn performEffect(self: *Vm, kind: EffectKind, nat: *const function.Native, args: []const Value) Error!Value {
    const result = switch (self.effect_mode) {
        .off => nat.func(@ptrCast(self), args) catch |e| return narrowError(e),
        .record => blk: {
            const r = nat.func(@ptrCast(self), args) catch |e| return narrowError(e);
            try logValue(self, kind, r);
            break :blk r;
        },
        .replay => try nextLoggedEffect(self, kind),
    };
    // S-B: string-producing effects (`getenv`, `argv`) are host text and must be
    // valid UTF-8. Validating *after* logging keeps record/replay in lockstep:
    // both modes hold the identical bytes here and raise (or pass) identically.
    // `clock`/`argc`/`random_seed` return ints → `validateHostText` no-ops.
    try self.validateHostText(result);
    if (kind == .clock) self.clock_last_ns = clockNs(result);
    onEffectCommitted(self);
    return result;
}

/// A `.clock` result in nanoseconds: `os.nsclock`'s integer as it is,
/// `os.clock`'s float seconds rounded. It reads the result, not the clock, so
/// a replay derives what the recording did. A value no clock gives (one from
/// a log this binary did not write) saturates rather than trapping.
fn clockNs(v: Value) i64 {
    if (v.isInt()) return v.asInt();
    if (v.isFloat()) return std.math.lossyCast(i64, @round(v.asFloat() * 1e9));
    return 0;
}

/// The single definition of a successfully committed host effect. Every effect
/// family calls this only after its own result/shape/version validation passes.
fn onEffectCommitted(self: *Vm) void {
    if (self.committed_effect_seq == std.math.maxInt(u64))
        @panic("VM committed effect sequence exhausted");
    self.committed_effect_seq += 1;
}

/// Append one effect to the ordered log (record mode), charging its encoded
/// size against `effect_log_limit` first (doc 65 §4.5). Shared by every
/// effect family. `e` is a scalar result; a string goes through `logValue`
/// and a `bytes` result through `logEffectBytes`.
fn logEffect(self: *Vm, e: Effect) Error!void {
    std.debug.assert(e.result == .value or e.result == .fail);
    try chargeEffectLog(self, effectlog.entrySize(e.result));
    try self.effect_log.append(self.gpa, e);
}

/// `logEffect` for a value result: a heap string is logged as its bytes
/// (the log holds no heap value, doc 86 §6.1).
fn logValue(self: *Vm, kind: EffectKind, v: Value) Error!void {
    if (!v.isHeap()) return logEffect(self, Effect.of(kind, v));
    const len = string.String.fromHeader(v.asHeap()).bytes().len;
    try chargeEffectLog(self, effectlog.entrySize(.{ .string = .{ .start = 0, .len = len } }));
    try self.effect_log.appendValue(self.gpa, kind, v);
}

/// `logEffect` for a `bytes` result: the content is copied into the log.
fn logEffectBytes(self: *Vm, kind: EffectKind, content: []const u8) Error!void {
    try chargeEffectLog(self, effectlog.entrySize(.{ .bytes = .{ .start = 0, .len = content.len } }));
    try self.effect_log.appendBytes(self.gpa, kind, content);
}

/// Doc 86 §9.6: append a host record (`hostops.zig`) to the log, encoded in
/// place in the log's byte buffer, charged against the log as any entry is.
/// On an error the log is as it was.
pub fn logHostRecord(self: *Vm, rec: hostrec.Record) LogError!void {
    std.debug.assert(self.effect_mode == .record);
    const log = self.effect_log;
    const start = log.bytes.items.len;
    errdefer log.bytes.shrinkRetainingCapacity(start);
    try (hostrec.Writer{ .list = &log.bytes, .gpa = self.gpa }).record(rec);
    const len = log.bytes.items.len - start;
    try chargeEffectLog(self, effectlog.entrySize(.{ .bytes = .{ .start = 0, .len = len } }));
    try log.appendWritten(self.gpa, .host, start, len);
}

/// An entry's result as the value the recording produced: a string is
/// interned into this VM now, at its consumption, as the recording interned
/// it when the host returned it, so a replay allocates what the recording did
/// when it did (doc 86 §6.1).
fn loggedValue(self: *Vm, r: Effect.Result) Error!Value {
    return switch (r) {
        .value => |v| v,
        .string => |span| try self.heap.internValue(self.effect_log.bytesOf(span)),
        // The decoder checks every entry's result against its kind
        // (`effectser.checkResultShape`), and the kinds read as a value
        // never log these; anything else is a log this binary did not write.
        .bytes, .fail => Error.EffectKindMismatch,
    };
}

/// What appending to the effect log fails with.
pub const LogError = error{ OutOfMemory, EffectLogLimit };

/// Refuse an entry of `size` encoded bytes that would take the log past the
/// cap. The append that follows counts it (`EffectLog.encoded`). A debug
/// session's keyframe falls due once the log holds its share of the
/// history budget in memory (`EffectLog.held`, which the entry grows by at
/// least `size`).
fn chargeEffectLog(self: *Vm, size: usize) error{EffectLogLimit}!void {
    if (self.effect_log_limit != 0 and self.effect_log.encoded + size > self.effect_log_limit) return error.EffectLogLimit;
    if (self.debug) |d| if (self.effect_log.held() +| size >= d.log_mark) {
        d.next_event_step = 0;
    };
}

/// Consume the next logged effect in call order (replay mode), checking the run
/// hasn't outgrown or diverged from the recording. Shared by `performEffect` and
/// the seed path so both enforce the same `EffectLogExhausted`/`EffectKindMismatch`
/// guarantees.
///
/// The cursor advances ONLY on acceptance — a rejected entry (wrong kind) stays
/// IN FRONT of the cursor. Cursor position is thereby a truthful record of
/// "entries consumed successfully", which `versionAlreadyConsumed`'s prefix scan
/// depends on: were a failed entry left behind the cursor, a later retry (a host
/// re-running a faulted-but-live VM, or a snapshot-resume) would mistake it for
/// a validated pin. Consumers whose validation goes BEYOND the kind (the Unicode
/// version check) must follow the same rule: peek via `peekLoggedEffect`,
/// validate, and only then advance.
fn nextLoggedEffect(self: *Vm, kind: EffectKind) Error!Value {
    const v = try loggedValue(self, try peekLoggedEffect(self, kind));
    self.effect_cursor += 1;
    return v;
}

/// The non-consuming half of `nextLoggedEffect`: bounds- and kind-check the
/// entry at the cursor and return its result WITHOUT advancing. For consumers
/// that must validate the value itself before committing the consume
/// (`pinSessionConstant`) — see the cursor-truthfulness contract above.
fn peekLoggedEffect(self: *Vm, kind: EffectKind) Error!Effect.Result {
    if (self.effect_cursor >= self.effect_log.len()) return Error.EffectLogExhausted;
    const e = self.effect_log.at(self.effect_cursor);
    if (e.kind != kind) return Error.EffectKindMismatch;
    return e.result;
}

/// Obtain `random()`'s one seed through the record/replay boundary. In
/// `off`/`record` it reads the injected entropy source (else the fixed
/// `default_random_seed`, doc 65 Q4) and, in `record`, logs it once as
/// `.random_seed` (a non-heap int) — the default seed too, so a replay never
/// needs to know whether the recording had a source. In `replay` it reads the
/// seed back from the log. Called lazily by `nativeRandom` the first time
/// `random()` runs; subsequent draws need no effect.
fn obtainRandomSeed(self: *Vm) Error!u64 {
    const seed = switch (self.effect_mode) {
        .off, .record => blk: {
            const seed = if (self.random_seed_source) |src| src.seed(src.ctx) else default_random_seed;
            if (self.effect_mode == .record) try logEffect(self, Effect.of(.random_seed, Value.int(@bitCast(seed))));
            break :blk seed;
        },
        .replay => blk: {
            const v = try nextLoggedEffect(self, .random_seed);
            break :blk @as(u64, @bitCast(v.asInt()));
        },
    };
    onEffectCommitted(self);
    return seed;
}

/// Pin a once-per-session constant through the record/replay boundary: the
/// shared mechanism behind `noteUnicodeVersion` and `noteIoErrorMode`. In
/// `off` it only marks `pinned`; in `record` it logs `want` as `kind`; in
/// `replay` it consumes that effect and refuses with `mismatch` if the
/// recording pinned a different value. Idempotent once `pinned` is set.
fn pinSessionConstant(self: *Vm, kind: EffectKind, want: i64, pinned: *bool, mismatch: Error) Error!void {
    // A keyframe carries the pin (doc 86 §6.1), so a resumed session that
    // pinned before the cut returns here too.
    if (pinned.*) return;
    switch (self.effect_mode) {
        .off => {},
        .record => try logEffect(self, Effect.of(kind, Value.int(want))),
        .replay => {
            // Peek, validate, THEN consume (the cursor-truthfulness contract
            // on `nextLoggedEffect`): on a mismatch the wrong entry must stay
            // IN FRONT of the cursor, so any later retry — a host re-running
            // this faulted-but-live VM, or a resumed session — re-validates
            // and re-raises.
            const r = try peekLoggedEffect(self, kind);
            // The decoder (effectser.checkResultShape) admits only an int
            // here, but a log built in memory need not have been decoded;
            // `asInt()` asserts int. A value we cannot read is, for our
            // purposes, the wrong value — refuse rather than assert on
            // hostile bytes.
            if (r != .value or r.value.tag != .int or r.value.asInt() != want) return mismatch;
            self.effect_cursor += 1; // accepted — consume
        },
    }
    pinned.* = true;
    onEffectCommitted(self);
}

/// Pin the active Unicode version through the record/replay boundary (S-C). The
/// case tables are a compiled-in constant, but their content churns between
/// Unicode releases, so the version is recorded **once per session** (at the first
/// `string.upper`/`string.lower`) and re-pinned on replay — mirroring the RNG seed
/// (`obtainRandomSeed`). In `off` it is a no-op marker; in `record` it logs the
/// compiled-in packed version; in `replay` it consumes that effect and refuses
/// (`UnicodeVersionMismatch`) if the recording was made under a different version
/// than this binary's table — a silent case-mapping divergence would break replay.
/// Called by `upper`/`lower` (stdlib/string.zig); idempotent after the first call.
///
/// Snapshot interaction: the keyframe carries the pin and the PRNG state (doc 86
/// §6.1), so a resumed session, replaying or recording on, neither consumes nor
/// logs the pin a second time.
pub fn noteUnicodeVersion(self: *Vm) Error!void {
    return pinSessionConstant(self, .unicode_version, unicode_case.unicode_version_packed, &self.unicode_version_pinned, Error.UnicodeVersionMismatch);
}

/// Pin the `io` error mode (doc 65 §4.4) through the record/replay boundary,
/// once per session, at the first host operation that can fail: the same
/// logged failure raises in one mode and returns `nil, msg, code` in the
/// other, so a replay under the other mode refuses (`IoErrorModeMismatch`).
/// Called by the `io`/`os` natives before their own effect.
pub fn noteIoErrorMode(self: *Vm) Error!void {
    return pinSessionConstant(self, .io_error_mode, @backingInt(self.io_errors), &self.io_errors_pinned, Error.IoErrorModeMismatch);
}

/// Log one `io`/`os` host operation's outcome (doc 65 §4.2) and commit it.
/// The native has already called the host (in `off`/`record`) and validated
/// what came back — a text read that is not UTF-8 is a `not_utf8` failure
/// here, never a string — so this only logs, in `record`. A `bytes` result
/// goes through `recordHostBytes`. In `replay` the native calls `replayHost`
/// instead.
pub fn recordHost(self: *Vm, kind: EffectKind, result: HostResult) Error!void {
    std.debug.assert(self.effect_mode != .replay);
    if (self.effect_mode == .record) switch (result) {
        .value => |v| try logValue(self, kind, v),
        .fail => |c| try logEffect(self, .{ .kind = kind, .result = .{ .fail = c } }),
        // A `bytes` result's content goes through `recordHostBytes`.
        .bytes => unreachable,
    };
    onEffectCommitted(self);
}

/// `recordHost` for a `b`-mode read's bytes, copied into the log.
pub fn recordHostBytes(self: *Vm, kind: EffectKind, content: []const u8) Error!void {
    std.debug.assert(self.effect_mode != .replay);
    if (self.effect_mode == .record) try logEffectBytes(self, kind, content);
    onEffectCommitted(self);
}

/// Replay one `io`/`os` host operation: consume the next logged outcome of
/// `kind`, which the decoder has already checked against the kind. A string
/// is interned now (`loggedValue`); a `bytes` result's content is
/// `effect_log.bytesOf(span)`, and the native builds a fresh byte array from
/// it.
pub fn replayHost(self: *Vm, kind: EffectKind) Error!HostResult {
    std.debug.assert(self.effect_mode == .replay);
    const r: HostResult = switch (try peekLoggedEffect(self, kind)) {
        .bytes => |span| .{ .bytes = span },
        .fail => |c| .{ .fail = c },
        .value => |v| .{ .value = v },
        .string => |span| .{ .value = try self.heap.internValue(self.effect_log.bytesOf(span)) },
    };
    self.effect_cursor += 1;
    onEffectCommitted(self);
    return r;
}

/// Read a file's content through the `file_read` record/replay boundary, for
/// `loadfile`/`dofile`/`require`. In `off`/`record` it reads the host system's
/// `readFile` (no host, or no `readFile`: the file can't be opened, doc 65 §5.3)
/// and, in `record`, logs the result once as `.file_read`. In
/// `replay` it reads the content back from the log and never touches disk. The
/// result is an interned heap **string** of the file bytes, or `nil` if the file
/// could not be opened (the caller turns that into Lua's `cannot open` message).
/// Public so the `loadfile`/`dofile` natives (stdlib/load.zig) can drive it — the
/// call site is the effect boundary, exactly like `clock`/`getenv`.
pub fn obtainFileRead(self: *Vm, path: []const u8) Error!Value {
    const result = switch (self.effect_mode) {
        .off, .record => blk: {
            const sys = self.system orelse break :blk try logFileRead(self, Value.nil());
            const read = sys.vtable.readFile orelse break :blk try logFileRead(self, Value.nil());
            const r = if (read(sys.ctx, path)) |bytes|
                try self.heap.internValue(bytes)
            else
                Value.nil();
            break :blk try logFileRead(self, r);
        },
        .replay => try nextLoggedEffect(self, .file_read),
    };
    // S-B: file content is host text and must be valid UTF-8 (a missing file is a
    // non-string `nil` → no-op). Validated after logging for the same record/replay
    // lockstep reason as `performEffect`.
    try self.validateHostText(result);
    onEffectCommitted(self);
    return result;
}

/// Read a package (or project-root) file through the `file_read` record/replay
/// boundary (doc 92 §5.5). In `off`/`record` it calls `self.package_reader`
/// (missing reader ⇒ file not found) and logs the content as `.file_read`; in
/// `replay` it consumes the logged `.file_read` without touching disk.
pub fn obtainPackageFileRead(self: *Vm, owner: pkg_map.OwnerId, shown_name: []const u8, rel_path: []const u8) Error!Value {
    const result = switch (self.effect_mode) {
        .off, .record => blk: {
            const reader = self.package_reader orelse break :blk try logFileRead(self, Value.nil());
            const r = switch (reader.read(reader.ctx, owner, shown_name, rel_path)) {
                .found => |bytes| try self.heap.internValue(bytes),
                .not_found => Value.nil(),
                .err => |msg| return self.raiseLocatedError(msg, 0),
            };
            break :blk try logFileRead(self, r);
        },
        .replay => try nextLoggedEffect(self, .file_read),
    };
    try self.validateHostText(result);
    onEffectCommitted(self);
    return result;
}

/// Check whether a readable non-directory file exists at `path` through the
/// `file_exists` record/replay boundary (doc 92 §5.2). Avoids reading file
/// contents while letting replay reach the same ambiguity verdict with files gone.
pub fn obtainFileExists(self: *Vm, path: []const u8) Error!bool {
    const exists: bool = switch (self.effect_mode) {
        .off, .record => blk: {
            const sys = self.system orelse break :blk try logFileExists(self, false);
            const ex = if (sys.vtable.fileExists) |f|
                f(sys.ctx, path)
            else if (sys.vtable.readFile) |r|
                r(sys.ctx, path) != null
            else
                false;
            break :blk try logFileExists(self, ex);
        },
        .replay => (try nextLoggedEffect(self, .file_exists)).asBool(),
    };
    onEffectCommitted(self);
    return exists;
}

/// Check whether a package (or project-root) file exists through the
/// `file_exists` record/replay boundary (doc 92 §5.2).
pub fn obtainPackageFileExists(self: *Vm, owner: pkg_map.OwnerId, shown_name: []const u8, rel_path: []const u8) Error!bool {
    const exists: bool = switch (self.effect_mode) {
        .off, .record => blk: {
            const reader = self.package_reader orelse break :blk try logFileExists(self, false);
            const ex = if (reader.exists) |f|
                f(reader.ctx, owner, shown_name, rel_path)
            else switch (reader.read(reader.ctx, owner, shown_name, rel_path)) {
                .found => true,
                .not_found => false,
                .err => |msg| return self.raiseLocatedError(msg, 0),
            };
            break :blk try logFileExists(self, ex);
        },
        .replay => (try nextLoggedEffect(self, .file_exists)).asBool(),
    };
    onEffectCommitted(self);
    return exists;
}

/// Log a `file_read` result in `record` mode; returns it.
fn logFileRead(self: *Vm, r: Value) Error!Value {
    if (self.effect_mode == .record) try logValue(self, .file_read, r);
    return r;
}

/// Query the process working directory through the existing `.getcwd` effect
/// boundary for lazy deduplication of mixed absolute/relative `package.path`
/// matches (doc 92 §5.2). Only available when both `env` and `files` system
/// groups are enabled and the host supplies `vtable.getcwd`; otherwise records
/// `.fail = .other` and returns `null` so the ambiguity error stands without
/// crashing or guessing.
pub fn obtainGetcwdForPathDedup(self: *Vm) Error!?Value {
    return switch (self.effect_mode) {
        .replay => switch (try replayHost(self, .getcwd)) {
            .value => |v| if (strBytes(v) != null) v else return Error.EffectKindMismatch,
            .fail => null,
            .bytes => return Error.EffectKindMismatch,
        },
        .off, .record => blk: {
            const r: system.Result([]const u8) = if (self.system_groups.env and self.system_groups.files) blk2: {
                const sys = self.system orelse break :blk2 .{ .fail = .other };
                const get = sys.vtable.getcwd orelse break :blk2 .{ .fail = .other };
                break :blk2 get(sys.ctx);
            } else .{ .fail = .other };
            const ok: ?[]const u8 = switch (r) {
                .ok => |s| if (std.unicode.utf8ValidateSlice(s)) s else null,
                .fail => null,
            };
            const v: ?Value = if (ok) |s| try self.heap.internValue(s) else null;
            try recordHost(self, .getcwd, if (v) |vv| .{ .value = vv } else .{ .fail = switch (r) {
                .fail => |c| c,
                .ok => .not_utf8,
            } });
            break :blk v;
        },
    };
}

/// Log a `file_exists` result in `record` mode; returns it.
fn logFileExists(self: *Vm, ex: bool) Error!bool {
    if (self.effect_mode == .record) try logValue(self, .file_exists, Value.boolean(ex));
    return ex;
}

/// `os.clock()` — the canonical first nondeterministic *input* (doc 02). Returns
/// the time since the VM got its clock (`Vm.setClockSource`) as **seconds, a
/// float** (Lua-faithful; `os.nsclock` exposes the integer nanoseconds). Lua's
/// is CPU time since the process started; this is elapsed time, so time spent
/// waiting counts. Pure-nondeterministic: two calls differ,
/// which is exactly why it must be recorded to replay deterministically. The
/// recorded `.clock` effect carries this float value (the `EffectResult` codec
/// round-trips float scalars; `replay` returns it verbatim without re-dividing).
/// Ignores its arguments. Reads the value through the embedder-injected
/// `Vm.clock` — the interpreter holds no platform clock of its own, so the
/// VM core compiles to any target (including `wasm32-freestanding`, which has no
/// clock syscall). With no source injected this is `ClockUnavailable`; the
/// `replay` path never reaches here (it feeds the log back in `performEffect`).
fn nativeClock(ctx: *anyopaque, args: []const Value) anyerror!Value {
    _ = args;
    const vm: *Vm = @ptrCast(@alignCast(ctx));
    const clock = vm.clock orelse return Error.ClockUnavailable;
    return Value.float(@as(f64, @floatFromInt(clock.sinceEpochNs())) / 1e9);
}

/// `os.nsclock()` — a mahina extension (no Lua equivalent): the same clock and
/// zero as `os.clock`, but returned as **integer nanoseconds** for high-resolution
/// timing. Shares `EffectKind.clock`; the recorded result is the int ns. Mixing
/// `os.clock` (float) and `os.nsclock` (int) in one run interleaves float/int
/// `.clock` entries in the log, consumed by call order on replay (the scalar shape
/// gate accepts both — see `effectser.resultShapeOf`).
fn nativeNsClock(ctx: *anyopaque, args: []const Value) anyerror!Value {
    _ = args;
    const vm: *Vm = @ptrCast(@alignCast(ctx));
    const clock = vm.clock orelse return Error.ClockUnavailable;
    return Value.int(clock.sinceEpochNs());
}

/// Uniform `u64` in `[0, span]` inclusive, drawn from `rng`. Mirrors PUC Lua's
/// `project` (lmathlib.c): spread `span`'s bits rightward into the smallest
/// Mersenne number `lim >= span`, mask each raw word with `lim`, and reject any
/// result still above `span` — so every value in `[0, span]` is equally likely
/// regardless of whether the interval size is a power of two. Implemented on the
/// raw `Xoshiro256.next()` word stream (not `std.Random.intRangeAtMost`) to keep
/// the integer draw a pure function of *our* code plus the pinned engine, off the
/// churning std surface (Rule Z-2) — so the stream is reproducible across runs,
/// replay, and the native/wasm engines. `span == maxInt(u64)` makes `lim` all-ones
/// (no rejection); `span == 0` returns 0 after consuming one word.
fn projectU64(rng: *std.Random.Xoshiro256, span: u64) u64 {
    var lim = span;
    var sh: u6 = 1;
    while (lim & (lim +% 1) != 0) : (sh = sh *% 2) lim |= lim >> sh;
    var r = rng.next() & lim;
    while (r > span) r = rng.next() & lim;
    return r;
}

/// `math.random([m [, n]])` — drawn from the VM's own PRNG. The nondeterministic
/// *input* is a single seed (the `.random_seed` effect), obtained lazily on the
/// first call (or set explicitly by `math.randomseed`) and recorded once; every
/// draw after that is pure VM state, so replay reproduces the whole stream from
/// that one logged seed. The PRNG is `std.Random.Xoshiro256` (pinned by name —
/// see `Vm.rng`), so a given seed yields the same sequence across runs and across
/// the native/wasm engines. Three forms (Lua 5.4):
///   - no args → float in `[0,1)`;
///   - one arg `n` → integer in `[1,n]`, except `n == 0` → a full-width random
///     integer (all 64 bits);
///   - two args `m,n` → integer in `[m,n]` inclusive (`m > n` is "interval is
///     empty", a bad-argument error).
/// mahina is Lua-*shaped*, not stream-compatible: the distribution matches PUC's
/// (uniform via `projectU64`) but the byte sequence does not (different engine).
fn nativeRandom(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm: *Vm = @ptrCast(@alignCast(ctx));

    // Validate ALL arguments and the interval BEFORE acquiring the seed, so an
    // invalid call (bad arg type, empty interval) raises its bad-argument error
    // without ever touching the entropy/effect boundary — otherwise a first-call
    // `math.random("x")`/`math.random(5,2)` would lazily pull (and in `record`
    // mode log, in `replay` consume) a `.random_seed` effect before erroring,
    // making invalid calls part of the recorded determinism (reviewers' catch).
    var low: i64 = 1;
    var up: i64 = undefined;
    var full_width = false; // the `math.random(0)` special case: a full 64-bit int
    if (args.len > 2) return vm.raiseLocatedError("wrong number of arguments", 1);
    if (args.len >= 1) {
        if (args.len == 1) {
            up = try vm.intArg(args, 0);
            if (up == 0) full_width = true;
        } else {
            low = try vm.intArg(args, 0);
            up = try vm.intArg(args, 1);
        }
        // Lua blames #1 for both forms.
        if (!full_width and low > up) return vm.badArgReason(1, "interval is empty");
    }

    // Known-valid (or the 0-arg float form): now seed lazily — on the first draw,
    // or honour an explicit `math.randomseed` that already set `vm.rng`.
    if (vm.rng == null) vm.rng = std.Random.Xoshiro256.init(try obtainRandomSeed(vm));
    const rng = &vm.rng.?;

    if (args.len == 0) return Value.float(rng.random().float(f64));
    if (full_width) return Value.int(@bitCast(rng.next()));
    // Project a raw word into [0, up-low] (unsigned span: can't overflow even for
    // the full [mininteger, maxinteger] interval), then shift back up to [low, up].
    const span: u64 = @as(u64, @bitCast(up)) -% @as(u64, @bitCast(low));
    const p = projectU64(rng, span);
    return Value.int(@bitCast(@as(u64, @bitCast(low)) +% p));
}

/// `math.randomseed([x])` — (re)seed the VM's PRNG. With an integer argument the
/// seed is deterministic (a pure function of the program, so it logs no effect and
/// in `replay` re-seeds identically without consuming the log). With no argument it
/// draws one fresh seed from the host entropy source through the `.random_seed`
/// record/replay boundary (`obtainRandomSeed`) — exactly like `random()`'s lazy
/// seed, so the entropy form is recorded and replayed for free, and is the fixed
/// default seed when no source is injected. mahina's Xoshiro256 takes a single
/// `u64` seed (not PUC's two words), so this returns the one seed actually used.
fn nativeRandomseed(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm: *Vm = @ptrCast(@alignCast(ctx));
    const seed: u64 = if (args.len == 0 or args[0].isNil())
        try obtainRandomSeed(vm)
    else
        @bitCast(try vm.intArg(args, 0));
    vm.rng = std.Random.Xoshiro256.init(seed);
    return Value.int(@bitCast(seed));
}

/// `os.getenv(name)` — read an environment variable. A nondeterministic input
/// (the `.getenv` effect): the host environment differs between machines/runs,
/// so it is recorded and replayed. Reads through the host system's `getenv`.
/// Returns the value as an interned heap string, or `nil` if unset — a
/// *set-but-empty* var returns an empty string, distinct from `nil`. The
/// `replay` path never reaches here (the logged result is fed back in
/// `performEffect`).
fn nativeGetenv(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm: *Vm = @ptrCast(@alignCast(ctx));
    const name = (if (args.len >= 1) strBytes(args[0]) else null) orelse
        return vm.badArg(1, "string", if (args.len >= 1) args[0] else null);
    const sys = vm.system orelse return Value.nil();
    const getenv = sys.vtable.getenv orelse return Value.nil();
    if (getenv(sys.ctx, name)) |val| return vm.heap.internValue(val);
    return Value.nil();
}

pub fn isLuaFunction(v: Value) bool {
    return v.isHeap() and v.heapType() == .function;
}

/// `print`'s arguments, as the native has them (a slice) or its activation
/// has them (its frame's varargs).
const PrintSliceArgs = struct {
    items: []const Value,
    fn len(self: @This()) usize {
        return self.items.len;
    }
    fn at(self: @This(), i: usize) Value {
        return self.items[i];
    }
};

const PrintVarArgs = struct {
    vm: *Vm,
    base: usize,
    n: usize,
    fn len(self: @This()) usize {
        return self.n;
    }
    fn at(self: @This(), i: usize) Value {
        return self.vm.regGet(self.base + i);
    }
};

/// `print`'s loop (doc 68 §7.5) from argument `i.*`. `answer`, when given, is
/// what the `__tostring` call for that argument returned, whose tab is
/// already written. Returns the `__tostring` Lua function it needs called for
/// argument `i.*` (the tab before it written), or null once the line is done.
/// What was written stays written.
fn printLoop(vm: *Vm, args: anytype, i: *usize, answer: ?Value) anyerror!?Value {
    const to_stdout = vm.out == null;
    const w = vm.out orelse io.stdout();
    if (answer) |a| {
        try w.writeAll(strBytes(try vm.tostringAnswer(a)).?);
        i.* += 1;
    }
    while (i.* < args.len()) : (i.* += 1) {
        const arg = args.at(i.*);
        if (i.* != 0) try w.writeAll("\t");
        // Honour `__tostring` when present; otherwise the default rendering
        // (no interning on the common path).
        const h = vm.tostringHandler(arg);
        if (h.isNil()) {
            try io.writeProgramValue(w, vm.heap, arg);
        } else if (isLuaFunction(h)) {
            return h;
        } else {
            try w.writeAll(strBytes(try vm.callToString(h, arg)).?);
        }
    }
    try w.writeAll("\n");
    if (to_stdout) io.stdoutWrote(true);
    return null;
}

/// `print`. A `__tostring` that is a Lua function is called from an
/// activation (doc 68 §7.5), so it can yield; the rest runs here.
fn nativePrint(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm: *Vm = @ptrCast(@alignCast(ctx));
    var i: usize = 0;
    if (try printLoop(vm, PrintSliceArgs{ .items = args }, &i, null) != null) {
        var w: [native_act.max_words]i64 = @splat(0);
        w[0] = @intCast(i);
        vm.act_seed = .{ .kind = .print, .words = w };
        return error.ActivateNative;
    }
    return Value.nil();
}

/// One step of `print`'s activation: `R0` is the index of the argument whose
/// `__tostring` is being called (nil before the first step, which takes the
/// native's seed and makes that call). Later steps write the answer and run
/// on to the next such argument, or to the end.
fn printStep(vm: *Vm, regs: RegWindow) Error!native_act.Next {
    const c = native_act.callReg(.print);
    const f = &vm.frames[vm.depth - 1];
    const args = PrintVarArgs{ .vm = vm, .base = f.varargs_base, .n = f.varargs_count };
    var i: usize = undefined;
    var handler: ?Value = undefined;
    if (regs.get(0).isNil()) {
        const seed = vm.takeActSeed();
        std.debug.assert(seed.kind == .print);
        i = @intCast(seed.words[0]);
        handler = vm.tostringHandler(args.at(i));
    } else {
        i = @intCast(regs.get(0).asInt());
        handler = printLoop(vm, args, &i, regs.get(c)) catch |e| return narrowError(e);
    }
    const h = handler orelse return .done;
    regs.setInt(0, @intCast(i));
    regs.set(c, h);
    regs.set(c + 1, args.at(i));
    return .call;
}

/// `print` called from Zig (`Vm.callValue`): it finishes from the state the
/// native left, calling the handlers through `callValue`.
fn printSync(vm: *Vm, seed: native_act.Seed, args: []const Value) Error!usize {
    std.debug.assert(seed.kind == .print);
    var i: usize = @intCast(seed.words[0]);
    var handler = vm.tostringHandler(args[i]);
    while (true) {
        var r: [1]Value = .{Value.nil()};
        const n = try vm.callValue(handler, &.{args[i]}, r[0..1]);
        handler = (printLoop(vm, PrintSliceArgs{ .items = args }, &i, if (n >= 1) r[0] else Value.nil()) catch |e| return narrowError(e)) orelse return 0;
    }
}

/// The two steps of `tostring`'s activation: the first makes the call of the
/// `__tostring` the native found (its seed), the second checks the answer.
fn tostringStep(vm: *Vm, regs: RegWindow) Error!native_act.Next {
    const c = native_act.callReg(.tostring);
    if (regs.get(1).isNil()) {
        const seed = vm.takeActSeed();
        std.debug.assert(seed.kind == .tostring);
        regs.setInt(1, 1);
        regs.set(c, seed.values[0]);
        regs.set(c + 1, regs.get(0));
        return .call;
    }
    regs.set(c, try vm.tostringAnswer(regs.get(c)));
    return .done;
}

fn tostringSync(vm: *Vm, seed: native_act.Seed, args: []const Value, results_out: []Value) Error!usize {
    std.debug.assert(seed.kind == .tostring);
    var r: [1]Value = .{Value.nil()};
    const n = try vm.callValue(seed.values[0], &.{args[0]}, r[0..1]);
    results_out[0] = try vm.tostringAnswer(if (n >= 1) r[0] else Value.nil());
    return 1;
}

/// `warn(msg1, ···)` — Lua 5.4 diagnostic warnings (lbaselib.c `luaB_warn` +
/// lauxlib.c default handler). Every argument must be a string. A *single* piece
/// beginning with `@` is a control message — recognized even while warnings are
/// off, so `@on` can re-enable: `@off` stops emission, `@on` restarts, any other
/// `@…` is ignored. Otherwise, when enabled, the string arguments are concatenated
/// and emitted as one line, prefixed `mahina warning: `, to stderr (`Vm.err`, or the
/// process stderr). Pure output, NOT a recorded effect (like `print`): the call is
/// a trace barrier and is never replayed, so it carries no `EffectKind`.
/// Doc 73 §7.5 `task.host_wait()`: wait on the host (`Vm.host_wait`) and
/// return true, or false at once when it has no way to wait. With `aio`
/// operations in flight (§7.6) the wait is the VM's own: one completion.
fn nativeHostWait(ctx: *anyopaque, args: []const Value) anyerror!Value {
    _ = args;
    const vm: *Vm = @ptrCast(@alignCast(ctx));
    if (vm.aio_inflight > 0) {
        try stdaio.wait(vm);
        return Value.boolean(true);
    }
    const hw = vm.host_wait orelse return Value.boolean(false);
    // Doc 86 §9.6: a replay cannot call the host's wait again. A host that
    // logs it (`host_flags.logged`) lets a replay perform its records instead;
    // otherwise, under a debug session that records, it is a barrier.
    if (!vm.host_flags.logged) if (vm.debug) |d| if (d.host_barrier) |f| {
        if (try f(d.ctx, vm, null)) {
            const mode = vm.effect_mode;
            vm.effect_mode = .off;
            defer vm.effect_mode = mode;
            try hw.wait(hw.ctx, vm);
            return Value.boolean(true);
        }
    };
    try hw.wait(hw.ctx, vm);
    return Value.boolean(true);
}

fn nativeWarn(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm: *Vm = @ptrCast(@alignCast(ctx));
    // At least one argument, and every argument must be a string — Lua checks all
    // pieces before any emission (so a bad piece never half-prints a warning).
    if (args.len < 1) return vm.badArg(1, "string", null);
    for (args, 0..) |a, i| {
        if (strBytes(a) == null) return vm.badArg(i + 1, "string", a);
    }
    // Control message: a single piece beginning with '@'. Checked before the
    // enabled-gate so `@on` works while warnings are off (Lua's `checkcontrol`
    // runs from both the on and off handlers).
    if (args.len == 1) {
        const b = strBytes(args[0]).?;
        if (b.len >= 1 and b[0] == '@') {
            if (std.mem.eql(u8, b, "@off")) {
                vm.warn_enabled = false;
            } else if (std.mem.eql(u8, b, "@on")) {
                vm.warn_enabled = true;
            }
            // unknown `@…` control messages are ignored
            return Value.nil();
        }
    }
    if (!vm.warn_enabled) return Value.nil();
    const to_stderr = vm.err == null;
    const w = vm.err orelse io.stderrWriter();
    // Diagnostics are **best-effort**: swallow any write/flush error (like
    // `io.eprint`) so `warn` can never turn a closed-stderr or full-buffer into a
    // VM fault. This is what keeps the unserialized `warn_enabled` sound — warn
    // touches only stderr (outside the byte-identical-stdout + effect-log replay
    // contract) and never the VM's success/error outcome, so a keyframe restore
    // resetting `warn_enabled` cannot perturb replayed execution.
    emitWarning(w, args) catch {};
    if (to_stderr) w.flush() catch {};
    return Value.nil();
}

/// Write one assembled `mahina warning: <args…>\n` line. Split out so `nativeWarn`
/// can treat the whole emission as a single best-effort unit (`catch {}`).
fn emitWarning(w: *io.Writer, args: []const Value) !void {
    try w.writeAll("mahina warning: ");
    for (args) |a| try w.writeAll(strBytes(a).?);
    try w.writeAll("\n");
}

// ---------------------------------------------------------------------------
// Minimal host stdlib (benchmark harness): io.write, plus the shared coercion
// helpers (`strBytes`, `coerceConcat`) the stdlib modules reuse. All pure host
// calls (no effects). See `base_natives`.
// ---------------------------------------------------------------------------

/// The bytes of `v` if it is a heap string, else null. Public so the stdlib
/// modules (`stdlib/basic.zig`, `stdlib/string.zig`) can reuse it qualified,
/// rather than each re-deriving the string-arg projection.
pub fn strBytes(v: Value) ?[]const u8 {
    if (v.isHeap() and v.heapType() == .string) return string.String.fromHeader(v.asHeap()).bytes();
    return null;
}

/// Coerce a concat operand to bytes: a string's own bytes, or a number formatted
/// into `buf` (at least `io.float_text_max` bytes) as `tostring` renders it.
/// Returns a slice valid until `buf` is reused.
pub fn coerceConcat(v: Value, buf: []u8) Error![]const u8 {
    return switch (v.tag) {
        .heap_ref => if (v.heapType() == .string)
            string.String.fromHeader(v.asHeap()).bytes()
        else
            Error.TypeError,
        .int => std.fmt.bufPrint(buf, "{d}", .{v.asInt()}) catch unreachable,
        .float => io.formatFloat(buf, v.asFloat()),
        else => Error.TypeError,
    };
}

/// The longest `..` result joined on the stack (`Vm.concat`): past it, a
/// result is long enough that building it in place beats the extra copy.
const concat_stack_max = gc.nominal_object_bytes;

/// A concat operand's bytes (`coerceConcat`) with their character facts.
const ConcatPart = struct { bytes: []const u8, cp_len: usize, ascii: bool };

fn concatPart(v: Value, buf: []u8) Error!ConcatPart {
    if (v.isHeap() and v.heapType() == .string) {
        const s = string.String.fromHeader(v.asHeap());
        return .{ .bytes = s.bytes(), .cp_len = s.cpLen(), .ascii = s.isAscii() };
    }
    // A number's text is ASCII.
    const text = try coerceConcat(v, buf);
    return .{ .bytes = text, .cp_len = text.len, .ascii = true };
}

/// `#v` — length of a string (code points, S-B) or table (border). Other types
/// error. Strings are code-point-native (design doc 06): `#s` reports the number
/// of Unicode characters via the cached `cp_len`, not the byte length. O(1).
pub fn lenOf(v: Value) Error!Value {
    // `#row_view` — the grid row's logical border (its `row_len` high-water).
    if (v.isRowView()) return Value.int(table.Table.rowViewLen(v));
    if (v.isHeap()) {
        return switch (v.heapType()) {
            .string => Value.int(@intCast(string.String.fromHeader(v.asHeap()).cpLen())),
            .table => Value.int(table.Table.fromHeader(v.asHeap()).length()),
            else => Error.TypeError,
        };
    }
    return Error.TypeError;
}

/// Apply a relative jump. `pc` has already advanced past the jump instruction,
/// so the offset is measured from the *next* instruction (offset 0 = no-op).
inline fn applyJump(pc: usize, offset: i32) usize {
    const signed: i64 = @as(i64, @intCast(pc)) + offset;
    return @intCast(signed);
}

/// Doc 20 §R1-3 / Phase 3: patched opcodes are dispatch-image details, never
/// recorder input. A recording that crosses a patched pc mirrors the immutable
/// canonical instruction, so trace IR is byte-identical to an unpatched run.
pub inline fn recordingMirrorInstr(proto: *const Proto, pc: usize, fetched: Instr) Instr {
    return if (fetched.op == .jfor_loop or fetched.op == .jloop or fetched.op == .jfunc_head or fetched.op == .jcont) proto.code[pc] else fetched;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------
//
// The test suite lives in sibling `*_test.zig` files (split by theme). Zig only
// analyses a file that is reachable by import, so this block is what makes them
// run under `zig build test`.

test {
    _ = @import("interp_bytecode_test.zig");
    _ = @import("interp_stdlib_test.zig");
    _ = @import("interp_semantics_test.zig");
    _ = @import("interp_determinism_test.zig");
    _ = @import("interp_effects_test.zig");
    _ = @import("interp_io_test.zig");
    _ = @import("interp_os_test.zig");
    _ = @import("interp_interrupt_test.zig");
    _ = @import("interp_proc_test.zig");
    _ = @import("interp_lua_compat_test.zig");
    _ = @import("interp_attrib_test.zig");
    _ = @import("interp_modules_test.zig");
    _ = @import("interp_replay_test.zig");
    _ = @import("interp_dispatch_test.zig");
    _ = @import("interp_gc_test.zig");
    _ = @import("interp_coroutine_test.zig");
    _ = @import("interp_uncaught_test.zig");
    _ = @import("interp_task_test.zig");
    _ = @import("interp_aio_test.zig");
    _ = @import("interp_phaseq_test.zig");
    _ = @import("interp_hosttrace_test.zig");
    _ = @import("interp_trace_test.zig");
    _ = @import("interp_fastblock_test.zig");
    _ = @import("interp_tier1a_test.zig");
    _ = @import("interp_native_test.zig");
    _ = @import("interp_fastcall_test.zig");
    _ = @import("interp_lanes_test.zig");
    _ = @import("interp_exit_side_test.zig");
    _ = @import("interp_framed_side_test.zig");
    _ = @import("interp_committed_test.zig");
    _ = @import("interp_nest_test.zig");
    _ = @import("interp_bool_test.zig");
    _ = @import("interp_template_test.zig");
    _ = @import("interp_glue_test.zig");
    _ = @import("interp_glue_cont_test.zig");
    _ = @import("interp_glue_motion_test.zig");
    _ = @import("interp_glue_boundary_test.zig");
}
/// Exercise the VM's private motion boundary without exposing a runtime API.
pub const GlueTest = if (builtin.is_test) struct {
    pub const noteGlueResume = Vm.noteGlueResume;
    pub const cachedCodeFor = Vm.cachedCodeFor;
    pub const selectRunnableGlue = Vm.selectRunnableGlue;
    pub const syncRegionCallerContext = Vm.syncRegionCallerContext;
    pub const moveGlueFrames = Vm.moveGlueFrames;
} else void;
