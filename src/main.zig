//! mahina CLI — run a mahina program through the tier-0 interpreter.
//!
//! Usage:
//!   mahina [options] <script.lua>   run a script file
//!   mahina [options] -e <chunk>     run a chunk given inline on the command line
//!
//! The driver walks the same path the test suite exercises —
//! parse → compile → tier-0 interpret — and just wires it to argv and the
//! process stdout/stderr. A program's own output (via `print`) goes to stdout
//! through the host-effect seam (`Vm.out`); parse/compile diagnostics and driver
//! errors go to stderr. Exit code is 0 on success, 1 on an I/O / syntax /
//! compile / runtime error, 2 on a usage error.
//!
//! The tracing JIT (Phases 5–6) is opt-in via `--trace` / `--trace-record-only`
//! / `--dump-traces`, default off — without a flag the driver is byte-for-byte
//! its pre-Phase-5 self. `--trace` records hot loops *and* runs them through the
//! tier-1a IR-interpreter (Phase 6); `--trace-record-only` records but lets tier-0
//! execute everything (Phase 5a, for inspecting IR in isolation); `--trace-no-opt`
//! records & executes but skips the trace optimizer (Phase 6b — raw IR). All are
//! output-transparent: an executed trace produces byte-identical output to tier-0
//! (it deopts to tier-0 on any guard failure), so the flags never change a
//! program's output — only whether, and how, hot loops are traced.

const std = @import("std");
const builtin = @import("builtin");
const mahina = @import("mahina");
const viz_assets = @import("viz_assets");
const viz_server = @import("viz_server.zig");
const fmt_cli = @import("fmt_cli.zig");
const test_cli = @import("test_cli.zig");
const pkg_http = @import("pkg_http.zig");
const pkg_registry = @import("pkg_registry.zig");
const pkg_pack = @import("pkg_pack.zig");
const pkg_cli = @import("pkg_cli.zig");
const self_update = @import("self_update.zig");

/// std's `SelfInfo` with JIT code kept out of its unwinder: in Debug and
/// ReleaseSafe `init.gpa` traces every allocation (see `src/jit_unwind.zig`).
pub const debug = mahina.jit_unwind.debug;

/// std's panic handler, preceded by a flush of the buffered stdout (doc 65
/// §6): when mahina itself panics, the program's output up to the crash still
/// reaches the file or pipe, ahead of the panic message on stderr.
pub const panic = std.debug.FullPanic(panicFlushingStdout);

fn panicFlushingStdout(msg: []const u8, first_trace_addr: ?usize) noreturn {
    @branchHint(.cold);
    mahina.io.flushForPanic();
    // Start the trace at the panic site, not in this wrapper.
    std.debug.defaultPanic(msg, first_trace_addr orelse @returnAddress());
}

const Diagnostics = mahina.diag.Diagnostics;

const usage =
    \\mahina — a Lua-shaped language (tier-0 interpreter)
    \\
    \\usage:
    \\  mahina [options]                start the REPL (doc 75 §6): edited lines and
    \\                                  history on a terminal, plain lines from a
    \\                                  pipe; `cd`, `export`, `unset` and `exit` are
    \\                                  shell shortcuts
    \\  mahina [options] <script.lua>   run a script file
    \\  mahina [options] -e <chunk>     run a chunk given inline
    \\  mahina viz [viz options] [trace.mahinatrace]
    \\                                  serve the trace visualiser on localhost
    \\                                  (`mahina viz --help`; a script named
    \\                                  `viz` runs as `./viz`)
    \\  mahina dap                      run the debug adapter on stdin/stdout
    \\                                  (`mahina dap --help`)
    \\  mahina lsp                      run the language server on stdin/stdout
    \\                                  (`mahina lsp --help`; a script named
    \\                                  `lsp` runs as `./lsp`)
    \\  mahina test [options] [paths]   discover and run test files in isolated
    \\                                  workers (`mahina test --help`)
    \\  mahina install [--locked]       install packages from mahina.toml / lockfile
    \\  mahina add <spec> [--as name]   add a dependency and install
    \\  mahina remove <name>            remove a dependency and update lockfile
    \\  mahina update [name]            raise dependency versions on their line
    \\  mahina show <name>              show version, dependents, and cache folder
    \\  mahina cache verify|clean       verify or clean the shared package cache
    \\  mahina self-update [command]     update the CLI; see `mahina self-update --help`
    \\  mahina publish [--check]        validate, pack, and publish package from CI
    \\                                  (a script named like a command runs as `./add`)
    \\
    \\options:
    \\  --trace              enable the tracing JIT: detect hot loops, record them
    \\                       to trace IR, and execute them in the tier-1a
    \\                       IR-interpreter (deopting to tier-0 on a guard miss).
    \\                       Output is identical to a plain run.
    \\  --trace-record-only  record hot loops but let tier-0 execute everything
    \\                       (Phase 5a) — for inspecting trace IR in isolation.
    \\  --trace-no-opt       skip the trace optimizer (constant folding / CSE /
    \\                       dead-code elimination); record & execute raw IR. Useful
    \\                       with --dump-traces to see unoptimized IR.
    \\  --jit-native         imply --trace and run hot traces as native x86-64
    \\                       machine code (tier-1b) when they compile; a loop whose
    \\                       trace does not stays on tier-0, bar the precise traces
    \\                       only tier-1a can run. Output is identical to a plain
    \\                       run. x86-64/Linux only; elsewhere it warns and no trace
    \\                       compiles (use --trace for tier-1a).
    \\  --dump-native        imply --jit-native and print each trace's compiled
    \\                       machine code (or "unsupported") to stderr after the run.
    \\  --dump-traces        imply --trace and print every recorded trace's IR to
    \\                       stderr after the run.
    \\  --trace-opportunities
    \\                       imply --trace and analyse every trace for optimisation
    \\                       waste signatures (dead carries, duplicate phis, …),
    \\                       printing them to stderr after the run.
    \\  --dump-aborts        imply --trace and log every recording that aborts, then
    \\                       print an aggregated table (anchor, reason, opcode, how
    \\                       far it got, recurrence count) to stderr after the run —
    \\                       diagnoses why a hot loop never tiers up.
    \\  --jit-debug          stream live JIT telemetry (dispatcher receipts, link
    \\                       arm/disarm events) to stderr as the program runs. Only
    \\                       compiled in with `zig build -Djit-debug=true`; a plain
    \\                       binary warns and ignores the flag.
    \\  --glue-census        count what tier 0 does between a loop a trace was
    \\                       running and the next loop trace (returns, calls,
    \\                       loop headers passed; doc 87 Phase 0) and print the
    \\                       counts to stderr after the run, one `[jit] glue:`
    \\                       line a fact. Needs tracing on (--trace).
    \\  --jit-coverage       imply --trace and enable JIT execution-coverage
    \\                       accounting, then print a one-line native-vs-tier-0
    \\                       loop-iteration summary to stderr after the run. Combine
    \\                       with --jit-native to measure the native path. NB: the
    \\                       per-back-edge accounting is not free, so do not use it
    \\                       when timing with --time.
    \\  --jit-stats          imply --trace + --jit-coverage and print the FULL JIT
    \\                       stats block to stderr after the run: event counters + the
    \\                       native-vs-tier-0 coverage split + a per-anchor table.
    \\  --jit-counters       imply --trace and print the event counters and the
    \\                       live-trace census (--jit-stats's first half) without
    \\                       coverage accounting, which turns entry patching off and
    \\                       so changes tiering: the numbers of the machine the
    \\                       benchmarks time.
    \\  --jit-no-exit-side-native  native traces take NO exit adapters (doc 56
    \\                       Phase 4 ablation): a hot attachable exit falls back to
    \\                       the coarse deopt instead of resuming mid-iteration in
    \\                       a side trace. On by default since doc 58 B2.
    \\  --jit-no-committed-exits  doc 89 ablation: no trace commits its exits;
    \\                       every exit replays the iteration from the anchor
    \\                       (entry replay) instead of restoring the state at its
    \\                       own resume pc. Committed exits are on by default.
    \\  --jit-no-loop-lane   a loop entered from tier 0 takes the long entry form
    \\                       and never the loop lane (doc 87 §5.6). The two make
    \\                       the same tiering decisions; the switch is for
    \\                       bisecting and for comparing their --jit-debug logs.
    \\  --trace-hotguard <N>  imply --trace and override the guard-failure threshold
    \\                       for side-trace recording (default 50).  When a specific
    \\                       guard fails this many times, the next back-edge records
    \\                       a side trace capturing the alternate path.
    \\  --trace-silent-budget <N>  imply --trace and override the promoted-cycle
    \\                       silent-transition budget (default 4096): the maximum
    \\                       trace-to-trace transitions one native call executes
    \\                       before the silent drain regains control. Tiering
    \\                       heuristic only — never affects program output.
    \\  --emit-traces <file> imply --trace and serialize the recorded trace cache
    \\                       to <file> (binschema wire format) after the run.
    \\  --emit-keyframe <file>
    \\                       serialize a whole-VM keyframe snapshot (the reachable
    \\                       heap graph + roots, binschema wire format) to <file>
    \\                       after the run. Independent of tracing.
    \\  --emit-effects <file>
    \\                       record the run's nondeterministic-input effect log
    \\                       (e.g. clock() results) and serialize it to <file>
    \\                       (binschema wire format) after the run.
    \\  --effect-log-limit <bytes>
    \\                       the cap on the --emit-effects log (doc 65 §4.5;
    \\                       default 1048576, 0 for none). A recording that
    \\                       would grow past it stops with an error.
    \\  --lua-io-errors      a failed io/os call returns Lua's nil, message,
    \\                       code instead of raising an error (doc 65 §4.4).
    \\  --emit-coverage <file>
    \\                       imply --trace + JIT coverage accounting and serialize
    \\                       the coverage artifact (native-vs-tier-0 split by
    \\                       iterations + time, event counters, per-anchor) to
    \\                       <file> (binschema wire format) after the run.
    \\  --system <groups>    the system interfaces the program gets (doc 65 §5.2):
    \\                       `all` (the default), `none`, or a comma-separated
    \\                       list of files, stdio, env, time, clock, random. A
    \\                       group that is off is absent: `io.open` is nil.
    \\  --mem-stats          wrap the process allocator in mem.TrackingAllocator and
    \\                       print byte-level accounting (peak/live/total bytes,
    \\                       alloc/free counts) to stderr after the run. Small
    \\                       constant per-allocation overhead; do not combine with
    \\                       --time benchmarking.
    \\  --time               print VM execute-only wall time to stderr after the
    \\                       run (the run alone, excluding parse/compile/emit). Kept
    \\                       free of JIT coverage accounting so the timing is clean;
    \\                       add --jit-coverage explicitly if you also want the split.
    \\  --version            print the version, commit, toolchain and target
    \\  -h, --help           show this help
    \\
;

/// Tracing-JIT options parsed from the command line (default: off). When
/// `enabled`, `execute` decides tier-1a participation: true ⇒ run cached traces
/// (`--trace`), false ⇒ record only, tier-0 executes (`--trace-record-only`).
const TraceOpts = struct {
    enabled: bool = false,
    execute: bool = true,
    optimize: bool = true,
    dump: bool = false,
    /// `--jit-native`: run hot traces as native machine code (tier-1b) where they
    /// fall in the proven int/bool subset; others stay on the tier-1a interpreter.
    native_codegen: bool = false,
    /// `--dump-native`: print each cached trace's compiled machine code (or its
    /// `unsupported` verdict) to stderr after the run.
    dump_native: bool = false,
    /// `--emit-traces <file>`: serialize the trace cache here after the run.
    emit_path: ?[]const u8 = null,
    /// `--emit-keyframe <file>`: serialize a whole-VM keyframe snapshot here after
    /// the run. Independent of tracing (a heap snapshot, not a trace artifact).
    keyframe_path: ?[]const u8 = null,
    /// `--emit-effects <file>`: record the nondeterministic-input effect log and
    /// serialize it here after the run (puts the VM in effect `record` mode).
    effects_path: ?[]const u8 = null,
    /// `--effect-log-limit <bytes>`: `Vm.effect_log_limit` (0: none).
    effect_log_limit: usize = mahina.interp.default_effect_log_limit,
    /// `--lua-io-errors`: `Vm.io_errors = .lua`.
    lua_io_errors: bool = false,
    /// `--emit-coverage <file>`: serialize the JIT execution-coverage artifact here
    /// after the run. Implies `--trace` + `coverage` (the accounting must be on).
    coverage_path: ?[]const u8 = null,
    /// `--time`: print the VM execute-only wall time (the `vm.run` call alone) to
    /// stderr after the run. Mirrors the browser's execute-only timing readout.
    time: bool = false,
    /// `--trace-opportunities`: imply `--trace` and run the trace-opportunity
    /// detector on every recorded+optimized trace, printing waste signatures to
    /// stderr after the run (like `--dump-traces` but for optimization signals).
    opportunities: bool = false,
    /// `--trace-hotguard <N>`: override the guard-failure threshold for side-trace
    /// recording (default 50).  When a specific guard fails this many times, the
    /// next back-edge records a side trace.
    hotguard: ?u32 = null,
    /// `--trace-silent-budget <N>`: override the promoted-cycle silent-transition
    /// budget (default 4096). B-3c sweep knob; tiering heuristic, never output.
    silent_budget: ?usize = null,
    /// `--jit-no-exit-side-native` clears it: doc 56 Phase 4 — native pages
    /// take exit adapters (`Config.exit_side_native`). On by default (doc 58 B2).
    exit_side_native: bool = true,
    /// `--jit-no-committed-exits` clears it: doc 89 committed exits
    /// (`Config.committed_exits`). On by default since doc 89 Phase 4.
    committed_exits: bool = true,
    /// `--jit-no-loop-lane` clears it: doc 87 §5.6, loop patches enter
    /// through the loop lane (`Config.loop_lane`). A bisecting switch.
    loop_lane: bool = true,
    /// `--dump-aborts`: imply `--trace`, record every abandoned recording into the
    /// abort log (`config.record_aborts`), and print the aggregated table to stderr
    /// after the run — which loop dies on which opcode/reason, and how far it got.
    dump_aborts: bool = false,
    /// `--jit-debug`: enable the live JIT debug log (`config.debug_log`). Only
    /// prints anything in a `-Djit-debug=true` build (the call sites are compiled
    /// out otherwise); a plain build warns to stderr and continues.
    jit_debug: bool = false,
    /// `--glue-census`: turn on the glue census (doc 87 Phase 0,
    /// `TraceState.enableGlueCensus`) and print it after the run. Counts
    /// only in a `-Djit-debug=true` build; a plain build warns and continues.
    glue_census: bool = false,
    /// `--jit-coverage` / `--jit-stats`: enable JIT execution-coverage accounting
    /// (`config.coverage`) — native-vs-tier-0 loop-iteration split, per anchor.
    /// Deliberately NOT implied by `--time`: the per-back-edge accounting is not
    /// free (a hashmap probe per interpreted iteration), so `--time` stays clean
    /// for benchmark timing and you opt into coverage explicitly.
    coverage: bool = false,
    /// `--jit-coverage`: after the run, print the ONE-LINE JIT coverage summary to
    /// stderr. Implies `--trace` + `coverage`. Subsumed by `--jit-stats` (which
    /// prints the full block), so the one-liner is skipped when `jit_stats` is set.
    jit_coverage: bool = false,
    /// `--jit-stats`: after the run, print the full JIT stats block (event counters
    /// + coverage split + per-anchor table) to stderr. Implies `--trace` +
    /// `coverage`; combine with `--jit-native` to measure the native path.
    jit_stats: bool = false,
    /// `--jit-counters`: after the run, print the event counters and the
    /// live-trace census (`trace.writeJitCounters`) to stderr. Implies
    /// `--trace`, NOT `coverage`: coverage turns entry patching off and so
    /// runs a different machine. Subsumed by `--jit-stats`.
    jit_counters: bool = false,
    /// `--trace-max-records <N>` (hidden): override
    /// `Config.snapshot_budget.max_records`. Output-neutral tiering switch.
    max_records: ?u32 = null,
    /// `--trace-max-slots <N>` (hidden): override
    /// `Config.snapshot_budget.max_slots`. Output-neutral tiering switch.
    max_slots: ?u32 = null,
    /// `--trace-max-depth <N>` (hidden): override
    /// `Config.snapshot_budget.max_depth`. Output-neutral tiering switch.
    max_depth: ?u8 = null,
    /// `--trace-max-length <N>` (hidden): override `Config.maxrecord`.
    /// Output-neutral tiering switch.
    max_length: ?u32 = null,
    /// `--system <groups>`: the interface groups `enableSystem` installs, and
    /// whether the clock and seed sources are wired (doc 65 §5.2).
    system: mahina.system.Groups = .all,
};

fn parseNumericTraceArg(comptime T: type, flag: []const u8, it: anytype) ?T {
    const val = it.next() orelse {
        mahina.io.eprint("mahina: error: {s} requires a numeric argument\n", .{flag});
        return null;
    };
    return std.fmt.parseUnsigned(T, val, 10) catch {
        mahina.io.eprint("mahina: error: {s} requires a numeric argument, got '{s}'\n", .{ flag, val });
        return null;
    };
}

/// `std.start` hands `main` the `smp_allocator` in a fast or small build
/// that links no libc and has threads (`callMain`); the block cache then
/// calls it directly instead of through its vtable. Any other process
/// allocator (the safe one, or a libc build's malloc) is called through it.
const process_gpa_is_smp = !builtin.cpu.arch.isWasm() and !builtin.link_libc and
    !builtin.single_threaded and (builtin.mode == .fast or builtin.mode == .small);
const BlockCache = mahina.mem.LargeBlockCacheOver(if (process_gpa_is_smp) &std.heap.SmpAllocator.vtable else null);

pub fn main(init: std.process.Init) u8 {
    // A program's stdout is buffered (fully, unless it is a terminal; doc 65
    // §6), so whatever is still in the buffer goes out here, on every return
    // path. Declared first, so it runs after every other deferred report.
    defer mahina.io.flush();
    // The VM's allocations go through a large-block cache over the process
    // allocator, which on its own maps and unmaps every block past 32 KiB
    // (`mem.LargeBlockCache`). Declared before every user of `gpa`, so its
    // deinit runs after they have freed theirs. The I/O threads and the
    // language server keep `init.gpa`: the cache is single-threaded.
    var block_cache = BlockCache.init(init.gpa, BlockCache.default_retain_floor);
    defer block_cache.deinit();
    // `--mem-stats` swaps `gpa` for a TrackingAllocator wrapper over that
    // (Rule Z-4: account at the boundary). The tracker must be declared
    // here — stable address for the vtable handle, and alive past `runSource` so
    // the deferred report sees final counts.
    var mem_tracker = mahina.mem.TrackingAllocator.init(block_cache.allocator());
    var mem_stats = false;
    defer if (mem_stats) {
        const s = mem_tracker.stats;
        mahina.io.eprint(
            "mahina: mem stats\n" ++
                "  peak bytes:        {d}\n" ++
                "  total bytes:       {d}\n" ++
                "  alloc calls:       {d}\n" ++
                "  free calls:        {d}\n" ++
                "  leaked bytes:      {d} ({d} allocations)\n",
            .{ s.peak_bytes, s.total_bytes, s.alloc_count, s.free_count, s.live_bytes, s.live_allocations },
        );
    };

    // Windows and WASI must decode the command line into memory; the process
    // arena owns it (the args live as long as `main`).
    var it = init.minimal.args.iterateAllocator(init.arena.allocator()) catch {
        mahina.io.eprint("mahina: out of memory reading the command line\n", .{});
        return 1;
    };
    defer it.deinit(); // no-op on Linux; correct on Windows/WASI
    _ = it.skip(); // skip argv[0]

    // `mahina viz …` is a subcommand. Its first argument is read ahead, so the
    // flag loop below starts from `pending` before pulling from `it`.
    var pending = it.next();
    if (pending) |arg| if (std.mem.eql(u8, arg, "viz")) return vizMain(init, &it);
    if (pending) |arg| if (std.mem.eql(u8, arg, "lsp")) return lspMain(init, &it);
    if (pending) |arg| if (std.mem.eql(u8, arg, "dap")) return dapMain(init, &it);
    if (pending) |arg| if (std.mem.eql(u8, arg, "fmt")) return fmtMain(init, &it);
    if (pending) |arg| if (std.mem.eql(u8, arg, "self-update")) return self_update.main(init, &it);
    if (pending) |arg| if (std.mem.eql(u8, arg, "test")) return test_cli.main(block_cache.allocator(), init.gpa, init.io, init.environ_map, &it);
    if (pending) |arg| if (pkg_cli.isSubcommand(arg)) {
        self_update.startup(init, false);
        return pkgCliMain(init, arg, &it);
    };

    // Leading options precede the script / `-e`; the first non-option argument
    // ends flag parsing.
    var topts: TraceOpts = .{};
    const first: ?[]const u8 = while (pending orelse it.next()) |arg| : (pending = null) {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            self_update.startup(init, false);
            mahina.io.print("{s}", .{usage});
            return 0;
        } else if (std.mem.eql(u8, arg, "--version")) {
            self_update.startup(init, false);
            printVersion();
            return 0;
        } else if (std.mem.eql(u8, arg, "--trace")) {
            topts.enabled = true;
        } else if (std.mem.eql(u8, arg, "--trace-record-only")) {
            topts.enabled = true;
            topts.execute = false;
        } else if (std.mem.eql(u8, arg, "--trace-no-opt")) {
            topts.enabled = true;
            topts.optimize = false;
        } else if (std.mem.eql(u8, arg, "--jit-native")) {
            topts.enabled = true;
            topts.execute = true;
            topts.native_codegen = true;
        } else if (std.mem.eql(u8, arg, "--dump-native")) {
            topts.enabled = true;
            topts.execute = true;
            topts.native_codegen = true;
            topts.dump_native = true;
        } else if (std.mem.eql(u8, arg, "--dump-traces")) {
            topts.enabled = true;
            topts.dump = true;
        } else if (std.mem.eql(u8, arg, "--trace-opportunities")) {
            topts.enabled = true;
            topts.opportunities = true;
        } else if (std.mem.eql(u8, arg, "--dump-aborts")) {
            topts.enabled = true;
            topts.dump_aborts = true;
        } else if (std.mem.eql(u8, arg, "--jit-debug")) {
            topts.jit_debug = true;
            if (!mahina.jitdbg.enabled) {
                mahina.io.eprint("mahina: warning: --jit-debug has no effect in this binary; rebuild with `zig build -Djit-debug=true`\n", .{});
            }
        } else if (std.mem.eql(u8, arg, "--glue-census")) {
            topts.glue_census = true;
        } else if (std.mem.eql(u8, arg, "--jit-coverage")) {
            topts.enabled = true;
            topts.execute = true;
            topts.coverage = true;
            topts.jit_coverage = true;
        } else if (std.mem.eql(u8, arg, "--jit-no-exit-side-native")) {
            topts.exit_side_native = false;
        } else if (std.mem.eql(u8, arg, "--jit-no-committed-exits")) {
            topts.committed_exits = false;
        } else if (std.mem.eql(u8, arg, "--jit-no-loop-lane")) {
            topts.loop_lane = false;
        } else if (std.mem.eql(u8, arg, "--jit-stats")) {
            topts.enabled = true;
            topts.execute = true;
            topts.coverage = true;
            topts.jit_stats = true;
        } else if (std.mem.eql(u8, arg, "--jit-counters")) {
            topts.enabled = true;
            topts.execute = true;
            topts.jit_counters = true;
        } else if (std.mem.eql(u8, arg, "--trace-hotguard")) {
            topts.enabled = true;
            topts.hotguard = parseNumericTraceArg(u32, "--trace-hotguard", &it) orelse return 2;
        } else if (std.mem.eql(u8, arg, "--trace-silent-budget")) {
            topts.enabled = true;
            topts.silent_budget = parseNumericTraceArg(usize, "--trace-silent-budget", &it) orelse return 2;
        } else if (std.mem.eql(u8, arg, "--trace-max-records")) {
            topts.enabled = true;
            topts.max_records = parseNumericTraceArg(u32, "--trace-max-records", &it) orelse return 2;
        } else if (std.mem.eql(u8, arg, "--trace-max-slots")) {
            topts.enabled = true;
            topts.max_slots = parseNumericTraceArg(u32, "--trace-max-slots", &it) orelse return 2;
        } else if (std.mem.eql(u8, arg, "--trace-max-depth")) {
            topts.enabled = true;
            topts.max_depth = parseNumericTraceArg(u8, "--trace-max-depth", &it) orelse return 2;
        } else if (std.mem.eql(u8, arg, "--trace-max-length")) {
            topts.enabled = true;
            topts.max_length = parseNumericTraceArg(u32, "--trace-max-length", &it) orelse return 2;
        } else if (std.mem.eql(u8, arg, "--emit-traces")) {
            topts.enabled = true;
            topts.emit_path = it.next() orelse {
                mahina.io.eprint("mahina: error: --emit-traces requires a <file> argument\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--emit-keyframe")) {
            topts.keyframe_path = it.next() orelse {
                mahina.io.eprint("mahina: error: --emit-keyframe requires a <file> argument\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--emit-effects")) {
            topts.effects_path = it.next() orelse {
                mahina.io.eprint("mahina: error: --emit-effects requires a <file> argument\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--emit-coverage")) {
            topts.enabled = true;
            topts.coverage = true;
            topts.coverage_path = it.next() orelse {
                mahina.io.eprint("mahina: error: --emit-coverage requires a <file> argument\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--lua-io-errors")) {
            topts.lua_io_errors = true;
        } else if (std.mem.eql(u8, arg, "--effect-log-limit")) {
            const val = it.next() orelse {
                mahina.io.eprint("mahina: error: --effect-log-limit requires a <bytes> argument\n", .{});
                return 2;
            };
            topts.effect_log_limit = std.fmt.parseUnsigned(usize, val, 10) catch {
                mahina.io.eprint("mahina: error: --effect-log-limit expects a byte count, got '{s}'\n", .{val});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--system")) {
            const val = it.next() orelse {
                mahina.io.eprint("mahina: error: --system requires a <groups> argument\n", .{});
                return 2;
            };
            topts.system = mahina.system.Groups.parse(val) orelse {
                mahina.io.eprint("mahina: error: --system: expected all, none, or a comma-separated list of files,stdio,env,time,clock,random; got '{s}'\n", .{val});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--mem-stats")) {
            mem_stats = true;
        } else if (std.mem.eql(u8, arg, "--time")) {
            topts.time = true;
        } else break arg;
    } else null;

    if (topts.emit_path == null and topts.keyframe_path == null and topts.effects_path == null and topts.coverage_path == null and
        !(if (first) |arg| std.mem.eql(u8, arg, "--replay") else false))
    {
        self_update.startup(init, first == null);
    }

    // Native codegen exists for one target. Elsewhere no trace has a page,
    // and under the flag a trace with no page is not entered (the anchor
    // walk's native safety net; only a precise trace still runs, on tier
    // 1a), so the flag would silently measure tier 0. Say so (stderr:
    // program output stays identical).
    if (topts.native_codegen and !mahina.nativegen.is_x64_linux) {
        mahina.io.eprint("mahina: warning: --jit-native: native code is x86-64 Linux only; " ++
            "on {s}-{s} hot loops stay on the tier-0 interpreter, bar the precise traces only tier 1a can run " ++
            "(use --trace instead to run every trace on tier 1a)\n", .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag) });
    }

    // Everything below allocates, so the gpa choice happens exactly here: after
    // flag parsing (which only compares argv strings), before first use.
    const gpa = if (mem_stats) mem_tracker.allocator() else block_cache.allocator();

    // No script and no `-e`: the REPL (doc 75 §6). Its program arguments are
    // none; `arg[0]` is the interpreter's name.
    const script = first orelse return replMain(gpa, init.gpa, init.io, topts, init.environ_map);

    if (std.mem.eql(u8, script, "-e")) {
        // argv strings are already NUL-terminated, so this is a `[:0]const u8`.
        const chunk = it.next() orelse {
            mahina.io.eprint("mahina: error: -e requires a chunk argument\n", .{});
            return 2;
        };
        // Program argv for `-e`: arg[0] = "-e", then any trailing user args.
        var prog_argv: std.ArrayList([]const u8) = .empty;
        defer prog_argv.deinit(gpa);
        prog_argv.append(gpa, "-e") catch return 1;
        while (it.next()) |a| prog_argv.append(gpa, a) catch return 1;
        return runSource(gpa, init.gpa, init.io, "=(command line)", chunk, topts, init.environ_map, prog_argv.items);
    }

    // Otherwise the first non-option argument is a script path.
    const source = mahina.io.readFileZ(gpa, init.io, script) catch |err| {
        mahina.io.eprint("mahina: error: cannot read '{s}': {s}\n", .{ script, @errorName(err) });
        return 1;
    };
    defer gpa.free(source);
    // Program argv for a script: arg[0] = the script path, then trailing user args.
    var prog_argv: std.ArrayList([]const u8) = .empty;
    defer prog_argv.deinit(gpa);
    prog_argv.append(gpa, script) catch return 1;
    while (it.next()) |a| prog_argv.append(gpa, a) catch return 1;
    return runSource(gpa, init.gpa, init.io, script, source, topts, init.environ_map, prog_argv.items);
}

/// `mahina` with no script: a read-eval-print loop on a VM that lives for the
/// session, on the terminal (edited, with history) or on piped lines.
fn replMain(gpa: std.mem.Allocator, thread_gpa: std.mem.Allocator, io: mahina.io.Io, topts: TraceOpts, env_map: *std.process.Environ.Map) u8 {
    var vm = mahina.interp.Vm.init(gpa) catch |err| {
        mahina.io.eprint("mahina: error: vm init failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer vm.deinit();
    var real_sys = mahina.host_system.RealSystem.init(gpa, io, env_map);
    real_sys.handle_signals = true;
    defer real_sys.deinit();
    var aio_host = mahina.aio_host.AioHost.init(thread_gpa, io);
    defer aio_host.deinit();
    if (configureVm(&vm, topts, &real_sys, &aio_host, &.{"mahina"})) |code| return code;
    const pkg_cache_root = pkgCacheDir(gpa, env_map);
    defer if (pkg_cache_root) |p| gpa.free(p);
    var pkg_proj = mahina.pkg.project.loadForCwd(gpa, io, .{ .cache_root = pkg_cache_root }) catch |err| {
        mahina.io.eprint("mahina: error: failed to load project: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer pkg_proj.deinit(gpa);
    switch (pkg_proj) {
        .none => {},
        .loaded => |*p| vm.setPackageMap(p.map, p.reader()) catch |err| {
            mahina.io.eprint("mahina: error: invalid package map: {s}\n", .{@errorName(err)});
            return 1;
        },
        .err => |msg| {
            mahina.io.eprint("mahina: error: {s}\n", .{msg});
            return 1;
        },
    }

    var session = mahina.repl.Session.init(gpa, &vm, mahina.io.stderrWriter());
    defer session.deinit();
    return mahina.repl.interactive(.{ .gpa = gpa, .io = io, .env = env_map }, &session) catch |err| {
        mahina.io.eprint("mahina: error: {s}\n", .{@errorName(err)});
        return 1;
    };
}

/// `mahina --version`: what this binary is and what it can do here.
fn printVersion() void {
    mahina.io.print(
        \\mahina {s}
        \\commit: {s}
        \\zig: {s}
        \\target: {s}-{s} (native JIT: {s})
        \\web UI (`mahina viz`): {s}
        \\
    , .{
        mahina.version,
        mahina.version_commit orelse "unknown (built without -Dversion-commit)",
        builtin.zig_version_string,
        @tagName(builtin.cpu.arch),
        @tagName(builtin.os.tag),
        if (mahina.nativegen.is_x64_linux) "yes" else "no, x86-64 Linux only",
        if (viz_assets.embedded) "built in" else "not built in",
    });
    if (self_update.available) mahina.io.print("self-update: available\n", .{});
}

const viz_usage =
    \\usage: mahina viz [options] [script] [trace.mahinatrace]
    \\
    \\Serve the trace visualiser on http://127.0.0.1 and open it in a browser.
    \\The visualiser runs programs in-browser (wasm); its differential validator
    \\also runs them through this binary. With a script, the editor opens on it
    \\and on the other source files (.mah, .mahina, .lua) of its directory tree,
    \\which it can require; they are re-read on every page load. With a
    \\.mahinatrace (from `mahina --emit-traces <file> <script>`), the page opens
    \\on it, also re-read on every page load.
    \\
    \\options:
    \\  --port <N>       listen on port N (default: any free port)
    \\  --no-open        print the URL but don't open a browser
    \\  --replay <path>  verify and open a saved recording directory or .mahinaeff
    \\  -h, --help       show this help
    \\
;

const lsp_usage =
    \\usage: mahina lsp [--stdio]
    \\
    \\Run the mahina language server (LSP 3.17) on stdin and stdout, until the
    \\client sends `exit` or closes the pipe. Configure an editor to start this
    \\command for mahina files. Diagnostics for the operator go to stderr; stdout
    \\carries protocol messages only.
    \\
    \\options:
    \\  --stdio      accepted for clients that always pass it (the only transport)
    \\  -h, --help   show this help
    \\
;

/// `mahina fmt`: format files, a tree, or stdin (doc 83 §8.1).
/// Package commands (`install`, `add`, `remove`, `update`, `show`, `cache`, doc 92 §8).
fn pkgCliMain(init: std.process.Init, subcmd: []const u8, it: *std.process.Args.Iterator) u8 {
    var args: std.ArrayList([]const u8) = .empty;
    while (it.next()) |arg| {
        args.append(init.arena.allocator(), arg) catch {
            mahina.io.eprint("mahina {s}: out of memory\n", .{subcmd});
            return 1;
        };
    }
    const pkg_cache = pkgCacheDir(init.gpa, init.environ_map);
    defer if (pkg_cache) |p| init.gpa.free(p);
    const idx_cache = userCacheSubdir(init.gpa, init.environ_map, "indexes");
    defer if (idx_cache) |p| init.gpa.free(p);
    const lock_dir = userCacheSubdir(init.gpa, init.environ_map, "locks");
    defer if (lock_dir) |p| init.gpa.free(p);

    const ctx: pkg_cli.RunContext = .{
        .gpa = init.gpa,
        .io = init.io,
        .environ_map = init.environ_map,
        .pkg_cache_root = pkg_cache,
        .index_cache_root = idx_cache,
        .lock_dir_root = lock_dir,
        .http_opts = .{ .environ_map = init.environ_map },
        .stdout = mahina.io.stdout(),
        .stderr = mahina.io.stderrWriter(),
    };
    const code = pkg_cli.run(&ctx, subcmd, args.items);
    ctx.stdout.flush() catch {};
    ctx.stderr.flush() catch {};
    return code;
}

fn fmtMain(init: std.process.Init, it: *std.process.Args.Iterator) u8 {
    var check = false;
    var stdin = false;
    var paths: std.ArrayList([]const u8) = .empty;
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            mahina.io.print("{s}", .{fmt_cli.usage});
            return 0;
        } else if (std.mem.eql(u8, arg, "--check")) {
            check = true;
        } else if (std.mem.eql(u8, arg, "--stdin")) {
            stdin = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            mahina.io.eprint("mahina fmt: error: unknown option '{s}'\n{s}", .{ arg, fmt_cli.usage });
            return 2;
        } else {
            paths.append(init.arena.allocator(), arg) catch {
                mahina.io.eprint("mahina fmt: out of memory\n", .{});
                return 1;
            };
        }
    }
    if (stdin) {
        if (check or paths.items.len > 0) {
            mahina.io.eprint("mahina fmt: error: --stdin takes no paths and no --check\n{s}", .{fmt_cli.usage});
            return 2;
        }
        return fmt_cli.formatStdin(init.gpa, init.io);
    }
    if (paths.items.len == 0) {
        mahina.io.eprint("mahina fmt: error: no paths given\n{s}", .{fmt_cli.usage});
        return 2;
    }
    const summary = fmt_cli.run(init.gpa, init.io, std.Io.Dir.cwd(), paths.items, check);
    return summary.exitCode(check);
}

/// `mahina lsp`: serve the language server over stdio.
fn lspMain(init: std.process.Init, it: *std.process.Args.Iterator) u8 {
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            mahina.io.print("{s}", .{lsp_usage});
            return 0;
        } else if (std.mem.eql(u8, arg, "--stdio")) {
            // The only transport; accepted because many clients always pass it.
        } else {
            mahina.io.eprint("mahina lsp: error: unknown argument '{s}'\n{s}", .{ arg, lsp_usage });
            return 2;
        }
    }
    // `init.gpa` is the thread-safe process allocator: the reader thread
    // allocates message bodies the worker frees.
    return mahina.lsp.host_stdio.run(init.gpa, mahina.lsp.host_stdio.stdioTransport(), .{
        .known_globals = &mahina.interp.builtin_global_names,
        .cache_dir = lspCacheDir(init.arena.allocator(), init.environ_map),
        .pkg_cache_dir = pkgCacheDir(init.arena.allocator(), init.environ_map),
    }) catch |err| {
        mahina.io.eprint("mahina lsp: error: {s}\n", .{@errorName(err)});
        return 1;
    };
}

const dap_usage =
    \\usage: mahina dap [--stdio]
    \\
    \\Run the debug adapter (Debug Adapter Protocol, doc 86) on stdin/stdout. An
    \\editor starts it and sends `launch` with the program to debug; the program
    \\runs in this process, on the tier-0 interpreter.
    \\
    \\The protocol owns stdin and stdout. The program's stdout and stderr reach the
    \\client as `output` events, and its stdin is the file the launch
    \\configuration names (`stdin`), else empty.
    \\
    \\Launch configuration: `program` (required), `args`, `cwd`, `stdin`,
    \\`system` (as `--system`), `stopOnEntry`.
    \\
    \\options:
    \\  --stdio     the only transport; accepted because many clients always pass it
    \\  -h, --help  show this help
    \\
;

/// What `mahina dap` needs of the process to run a launched program: the real
/// system behind it, and its stdin.
const DapEnv = struct {
    gpa: std.mem.Allocator,
    io: mahina.io.Io,
    environ_map: *std.process.Environ.Map,
    real_sys: mahina.host_system.RealSystem,
    aio_host: mahina.aio_host.AioHost,
    /// The file the program reads as stdin, opened at launch.
    stdin: ?std.Io.File = null,
    /// Project package map loaded for the launched script (doc 92 §5.5).
    pkg_proj: mahina.pkg.project.LoadResult = .none,
    /// Formatted project-load error owned across the `configure` return.
    pkg_err: ?[]u8 = null,
    /// Parsed `run.json` manifest when replaying a saved recording (doc 96 §3.7).
    rec_manifest: ?mahina.test_record.OwnedRunManifest = null,
    /// Resolved `effects.mahinaeff` path owned across launch.
    rec_effects_path: ?[]u8 = null,

    fn deinitPkg(self: *DapEnv) void {
        self.pkg_proj.deinit(self.gpa);
        self.pkg_proj = .none;
        if (self.pkg_err) |e| {
            self.gpa.free(e);
            self.pkg_err = null;
        }
        if (self.rec_manifest) |*m| {
            m.deinit();
            self.rec_manifest = null;
        }
        if (self.rec_effects_path) |p| {
            self.gpa.free(p);
            self.rec_effects_path = null;
        }
    }

    fn resolveLaunch(ctx: *anyopaque, arena: std.mem.Allocator, cfg: *mahina.dap.adapter.LaunchConfig) ?[]const u8 {
        const self: *DapEnv = @ptrCast(@alignCast(ctx));
        const input = cfg.recordingDir orelse cfg.effectsFile orelse return null;

        self.deinitPkg();
        const resolved = mahina.test_record.resolveRecording(self.gpa, self.io, input) catch |err| {
            self.pkg_err = std.fmt.allocPrint(self.gpa, "launch: cannot open recording '{s}': {s}", .{ input, @errorName(err) }) catch return "launch: cannot open recording";
            return self.pkg_err.?;
        };
        self.rec_effects_path = resolved.effects_path;
        defer if (resolved.manifest_path) |mp| self.gpa.free(mp);

        if (resolved.manifest_path) |man_path| {
            const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, man_path, self.gpa, .limited(8 * 1024 * 1024)) catch |err| {
                self.pkg_err = std.fmt.allocPrint(self.gpa, "launch: cannot read '{s}': {s}", .{ man_path, @errorName(err) }) catch return "launch: cannot read run.json";
                return self.pkg_err.?;
            };
            defer self.gpa.free(bytes);

            var owned = mahina.test_record.parseRunManifest(self.gpa, bytes) catch |err| {
                self.pkg_err = std.fmt.allocPrint(self.gpa, "launch: invalid '{s}': {s}", .{ man_path, @errorName(err) }) catch return "launch: invalid run.json";
                return self.pkg_err.?;
            };
            const verify = mahina.test_record.verifySourcesOnDisk(self.gpa, self.io, owned.manifest) catch {
                owned.deinit();
                return "launch: out of memory verifying sources";
            };
            switch (verify) {
                .ok => {},
                .mismatch => |msg| {
                    owned.deinit();
                    self.pkg_err = msg;
                    return self.pkg_err.?;
                },
            }
            const m = owned.manifest;
            if (cfg.cwd == null and m.cwd.len > 0) cfg.cwd = arena.dupe(u8, m.cwd) catch return "launch: out of memory";
            if (cfg.program == null and m.file.len > 0) cfg.program = arena.dupe(u8, m.file) catch return "launch: out of memory";
            if (cfg.stopAtSafepoint == null and !cfg.stopOnEntry and m.failed_cases.len > 0 and m.failed_cases[0].fail_safepoint > 0) {
                cfg.stopAtSafepoint = m.failed_cases[0].fail_safepoint;
            }
            self.rec_manifest = owned;
        }
        return null;
    }

    /// `Hooks.configure`: apply a launch configuration to the idle VM.
    fn configure(ctx: *anyopaque, vm: *mahina.interp.Vm, cfg: mahina.dap.adapter.LaunchConfig) ?[]const u8 {
        const self: *DapEnv = @ptrCast(@alignCast(ctx));
        const is_replay = self.rec_effects_path != null;
        var topts: TraceOpts = .{};
        if (self.rec_manifest) |*rm| {
            topts.system = rm.manifest.system_groups;
            topts.lua_io_errors = rm.manifest.engine_flags.lua_io_errors;
        }
        if (cfg.system) |groups| {
            topts.system = mahina.system.Groups.parse(groups) orelse
                return "launch: `system` must be all, none, or a comma-separated list of files, stdio, env, time, clock, random";
        }
        if (cfg.cwd) |dir| std.process.setCurrentPath(self.io, dir) catch return "launch: cannot change to the `cwd` directory";
        const stdin_path = cfg.stdin orelse if (builtin.os.tag == .windows) "NUL" else "/dev/null";
        const stdin = std.Io.Dir.cwd().openFile(self.io, stdin_path, .{}) catch return "launch: cannot open the `stdin` file";
        if (self.stdin) |old| old.close(self.io);
        self.stdin = stdin;
        self.real_sys.stdin_file = stdin;

        const argv = blk: {
            if (self.rec_manifest) |*rm| {
                if (rm.manifest.argv.len > 0 and cfg.args.len == 0) {
                    const a = self.gpa.alloc([]const u8, rm.manifest.argv.len) catch return "launch: out of memory";
                    @memcpy(a, rm.manifest.argv);
                    break :blk a;
                }
            }
            const a = self.gpa.alloc([]const u8, cfg.args.len + 1) catch return "launch: out of memory";
            a[0] = cfg.program orelse "";
            @memcpy(a[1..], cfg.args);
            break :blk a;
        };
        defer self.gpa.free(argv);
        if (configureVm(vm, topts, &self.real_sys, &self.aio_host, argv) != null) return "launch: the VM could not be configured; see the adapter's stderr";

        if (is_replay) {
            if (self.rec_manifest) |*rm| {
                vm.test_config = rm.manifest.test_config;
                if (!rm.manifest.package_map.isEmpty()) {
                    vm.setPackageMap(rm.manifest.package_map, null) catch |err| {
                        self.pkg_err = std.fmt.allocPrint(self.gpa, "launch: invalid recorded package map: {s}", .{@errorName(err)}) catch return "launch: invalid recorded package map";
                        return self.pkg_err.?;
                    };
                }
            }
            const eff_path = self.rec_effects_path.?;
            const eff_bytes = std.Io.Dir.cwd().readFileAlloc(self.io, eff_path, self.gpa, .limited(256 * 1024 * 1024)) catch |err| {
                self.pkg_err = std.fmt.allocPrint(self.gpa, "launch: cannot read '{s}': {s}", .{ eff_path, @errorName(err) }) catch return "launch: cannot read effects file";
                return self.pkg_err.?;
            };
            defer self.gpa.free(eff_bytes);
            mahina.effectser.decodeInto(vm.effect_log, vm.gpa, eff_bytes) catch |err| {
                self.pkg_err = std.fmt.allocPrint(self.gpa, "launch: invalid effects file '{s}': {s}", .{ eff_path, @errorName(err) }) catch return "launch: invalid effects file";
                return self.pkg_err.?;
            };
            vm.effect_mode = .replay;
            return null;
        }

        self.deinitPkg();
        if (cfg.program) |prog| {
            const pkg_cache_root = pkgCacheDir(self.gpa, self.environ_map);
            defer if (pkg_cache_root) |p| self.gpa.free(p);
            self.pkg_proj = mahina.pkg.project.loadForScript(self.gpa, self.io, prog, .{ .cache_root = pkg_cache_root }) catch |err| {
                self.pkg_err = std.fmt.allocPrint(self.gpa, "launch: failed to load project: {s}", .{@errorName(err)}) catch return "launch: failed to load project";
                return self.pkg_err.?;
            };
            switch (self.pkg_proj) {
                .none => {},
                .loaded => |*p| vm.setPackageMap(p.map, p.reader()) catch |err| {
                    self.pkg_err = std.fmt.allocPrint(self.gpa, "launch: invalid package map: {s}", .{@errorName(err)}) catch return "launch: invalid package map";
                    return self.pkg_err.?;
                },
                .err => |msg| {
                    self.pkg_err = std.fmt.allocPrint(self.gpa, "launch: {s}", .{msg}) catch return "launch: project error";
                    return self.pkg_err.?;
                },
            }
        }
        return null;
    }

    /// `Hooks.renew`, for `restart`: a fresh VM in place of `vm`, and a
    /// fresh system behind it, so no file, process or `aio` operation of the
    /// old run survives into the new one.
    fn renew(ctx: *anyopaque, vm: *mahina.interp.Vm) ?[]const u8 {
        const self: *DapEnv = @ptrCast(@alignCast(ctx));
        // Built first, so a failure leaves the old VM as it was.
        const fresh = mahina.interp.Vm.init(self.gpa) catch return "restart: a new VM could not be built";
        // `aio`'s workers go before the VM they report to.
        self.aio_host.deinit();
        vm.deinit();
        vm.* = fresh;
        self.deinitPkg();
        self.real_sys.deinit();
        if (self.stdin) |f| f.close(self.io);
        self.stdin = null;
        self.real_sys = mahina.host_system.RealSystem.init(self.gpa, self.io, self.environ_map);
        self.aio_host = mahina.aio_host.AioHost.init(self.gpa, self.io);
        return null;
    }
};

/// `mahina dap`: serve the debug adapter over stdio.
fn dapMain(init: std.process.Init, it: *std.process.Args.Iterator) u8 {
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            mahina.io.print("{s}", .{dap_usage});
            return 0;
        } else if (std.mem.eql(u8, arg, "--stdio")) {
            // The only transport; accepted because many clients always pass it.
        } else {
            mahina.io.eprint("mahina dap: error: unknown argument '{s}'\n{s}", .{ arg, dap_usage });
            return 2;
        }
    }
    // Before anything is written: the protocol leaves fds 0 and 1.
    const channel = mahina.dap.stdio.isolate(init.io) catch |err| {
        mahina.io.eprint("mahina dap: error: cannot take over stdin and stdout: {s}\n", .{@errorName(err)});
        return 1;
    };
    // `init.gpa` is the thread-safe process allocator: the reader thread
    // allocates message bodies the adapter frees.
    const gpa = init.gpa;
    var vm = mahina.interp.Vm.init(gpa) catch |err| {
        mahina.io.eprint("mahina dap: error: vm init failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer vm.deinit();
    var env: DapEnv = .{
        .gpa = gpa,
        .io = init.io,
        .environ_map = init.environ_map,
        .real_sys = mahina.host_system.RealSystem.init(gpa, init.io, init.environ_map),
        .aio_host = mahina.aio_host.AioHost.init(gpa, init.io),
    };
    defer env.deinitPkg();
    defer env.aio_host.deinit();
    defer env.real_sys.deinit();
    defer if (env.stdin) |f| f.close(init.io);
    return mahina.dap.stdio.run(gpa, init.io, &vm, channel, .{ .ctx = &env, .resolve_launch = DapEnv.resolveLaunch, .configure = DapEnv.configure, .renew = DapEnv.renew }, .{}) catch |err| {
        mahina.io.eprint("mahina dap: error: {s}\n", .{@errorName(err)});
        return 1;
    };
}

/// Where `mahina lsp` keeps its workspace symbol index between sessions:
/// `$XDG_CACHE_HOME/mahina/lsp`, else `~/.cache/mahina/lsp`; null (none kept)
/// when neither is known.
fn lspCacheDir(a: std.mem.Allocator, env: *const std.process.Environ.Map) ?[]const u8 {
    return userCacheSubdir(a, env, "lsp");
}

/// Where unpacked registry packages live (doc 92 §7):
/// `$XDG_CACHE_HOME/mahina/packages`, else `~/.cache/mahina/packages`.
fn pkgCacheDir(a: std.mem.Allocator, env: *const std.process.Environ.Map) ?[]const u8 {
    return userCacheSubdir(a, env, "packages");
}

fn userCacheSubdir(a: std.mem.Allocator, env: *const std.process.Environ.Map, sub: []const u8) ?[]const u8 {
    if (env.get("XDG_CACHE_HOME")) |x| if (x.len > 0 and x[0] == '/') {
        return std.fs.path.join(a, &.{ x, "mahina", sub }) catch null;
    };
    const home = env.get("HOME") orelse return null;
    if (home.len == 0) return null;
    return std.fs.path.join(a, &.{ home, ".cache", "mahina", sub }) catch null;
}

/// `mahina viz`: parse its options and serve until interrupted.
fn vizMain(init: std.process.Init, it: *std.process.Args.Iterator) u8 {
    var opts: viz_server.Options = .{};
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            mahina.io.print("{s}", .{viz_usage});
            return 0;
        } else if (std.mem.eql(u8, arg, "--port")) {
            const text = it.next() orelse {
                mahina.io.eprint("mahina viz: error: --port requires a number\n", .{});
                return 2;
            };
            opts.port = std.fmt.parseInt(u16, text, 10) catch {
                mahina.io.eprint("mahina viz: error: bad port '{s}'\n", .{text});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--no-open")) {
            opts.open_browser = false;
        } else if (std.mem.eql(u8, arg, "--replay")) {
            const p = it.next() orelse {
                mahina.io.eprint("mahina viz: error: --replay requires a recording directory or .mahinaeff path\n", .{});
                return 2;
            };
            opts.replay_path = p;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            mahina.io.eprint("mahina viz: error: unknown option '{s}'\n{s}", .{ arg, viz_usage });
            return 2;
        } else if (std.mem.endsWith(u8, arg, ".mahinatrace")) {
            if (opts.trace_path != null) {
                mahina.io.eprint("mahina viz: error: one trace file at most\n{s}", .{viz_usage});
                return 2;
            }
            opts.trace_path = arg;
        } else if (opts.program_path != null) {
            mahina.io.eprint("mahina viz: error: one script at most\n{s}", .{viz_usage});
            return 2;
        } else {
            opts.program_path = arg;
        }
    }
    if (opts.replay_path) |rp| {
        var err_msg: ?[]u8 = null;
        defer if (err_msg) |m| init.gpa.free(m);
        const check_json = viz_server.buildReplayJson(init.gpa, init.io, rp, &err_msg) catch |err| {
            if (err_msg) |m| {
                mahina.io.eprint("mahina viz: {s}\n", .{m});
            } else {
                mahina.io.eprint("mahina viz: error: {s}\n", .{@errorName(err)});
            }
            return 1;
        };
        init.gpa.free(check_json);
    }
    if (!viz_assets.embedded) {
        mahina.io.eprint("mahina viz: error: this build has no web UI; build with `just cli` " ++
            "(or `zig build -Dviz-dist=<built viz/dist>`)\n", .{});
        return 1;
    }
    viz_server.serve(init.gpa, init.io, &viz_assets.files, init.environ_map, opts) catch |err| {
        mahina.io.eprint("mahina viz: error: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

/// Everything a fresh VM needs from the CLI before it runs anything: the
/// tracing options, the clock and entropy, the real OS behind `io`/`os`/`proc`
/// (`real_sys`, which the caller keeps alive and deinitialises), `aio`, the
/// `arg` table and the effect-log settings. The exit code if it cannot.
fn configureVm(vm: *mahina.interp.Vm, topts: TraceOpts, real_sys: *mahina.host_system.RealSystem, aio_host: *mahina.aio_host.AioHost, argv: []const []const u8) ?u8 {
    const gpa = real_sys.gpa;
    // Opt into the tracing JIT before running. Off by default ⇒ identical to the
    // pre-Phase-5 path; `--trace` ⇒ record *and* execute hot loops via tier-1a;
    // `--trace-record-only` ⇒ record but tier-0 executes everything.
    vm.trace.config.enabled = topts.enabled;
    vm.trace.config.execute = topts.execute;
    vm.trace.config.optimize = topts.optimize;
    vm.trace.config.native_codegen = topts.native_codegen;
    vm.trace.config.record_aborts = topts.dump_aborts;
    vm.trace.config.debug_log = topts.jit_debug;
    if (topts.glue_census) vm.trace.enableGlueCensus() catch {
        mahina.io.eprint("mahina: warning: --glue-census: out of memory, the census is off\n", .{});
    };
    vm.trace.config.coverage = topts.coverage;
    if (topts.hotguard) |v| vm.trace.config.hotguard = v;
    if (topts.silent_budget) |v| vm.trace.config.silent_budget = v;
    if (topts.max_records) |v| vm.trace.config.snapshot_budget.max_records = v;
    if (topts.max_slots) |v| vm.trace.config.snapshot_budget.max_slots = v;
    if (topts.max_depth) |v| vm.trace.config.snapshot_budget.max_depth = v;
    if (topts.max_length) |v| vm.trace.config.maxrecord = v;
    vm.trace.config.exit_side_native = topts.exit_side_native;
    vm.trace.config.loop_lane = topts.loop_lane;
    vm.trace.config.committed_exits = topts.committed_exits;
    // Inject the native clock. The interpreter holds no platform clock of its own
    // (so the VM core stays portable, incl. wasm); the host that builds the VM —
    // here, the CLI — supplies one. This is the single place the OS clock syscall
    // lives now.
    if (topts.system.clock) vm.setClockSource(.{ .ctx = &clock_ctx, .nowNs = &nativeClockNs });
    // Inject the native seed source for `random()`. The VM owns the PRNG; the host
    // supplies only the one nondeterministic seed (OS entropy here).
    if (topts.system.random) vm.random_seed_source = .{ .ctx = &rng_ctx, .seed = &nativeRandomSeed };
    // The real OS behind `io`/`os` and `require`/`loadfile`/`dofile` (doc 65
    // §5): every group unless `--system` says otherwise. Module loading is
    // not a group, so the system is wired whatever the groups. `real_sys`
    // outlives `vm.run` below.
    vm.system = real_sys.system();
    vm.enableSystem(topts.system) catch |err| {
        mahina.io.eprint("mahina: error: vm init failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    // Doc 73 §7.6 & doc 95 §4: `aio`'s operations (file workers + lazy process
    // multiplexer). Forward `real_sys`'s active env and CLI signal setting.
    aio_host.env_sys = real_sys;
    aio_host.handle_signals = real_sys.handle_signals;
    aio_host.interrupt_heap = if (real_sys.handle_signals) vm.heap else null;
    vm.enableAio(aio_host.host()) catch |err| {
        mahina.io.eprint("mahina: error: vm init failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    // Fill the global `arg` table from the program's command line (load-time host
    // input; keeps the exec core deterministic). `arg[0]` = script path.
    vm.populateArgs(argv) catch |err| {
        // A non-UTF-8 arg raises a located `LuaError` whose message lives in
        // `pending_error` (load-time, so `describeFault` sees no frame and would
        // only print the error name) — render the value directly.
        if (vm.pending_error) |ev| {
            var fault_arena = std.heap.ArenaAllocator.init(gpa);
            defer fault_arena.deinit();
            const msg = mahina.interp.Vm.renderErrorValue(ev, fault_arena.allocator()) catch @errorName(err);
            mahina.io.eprint("mahina: error: {s}\n", .{msg});
        } else {
            mahina.io.eprint("mahina: error: populating arg table failed: {s}\n", .{@errorName(err)});
        }
        return 1;
    };
    // `--emit-effects` records the nondeterministic-input log during the run.
    if (topts.effects_path != null) vm.effect_mode = .record;
    vm.effect_log_limit = topts.effect_log_limit;
    vm.io_errors = if (topts.lua_io_errors) .lua else .raise;
    return null;
}

/// Parse, compile, and run one source chunk. Returns the process exit code.
/// `name` labels the chunk in diagnostics (a file path or a synthetic name).
/// `topts` controls the tracing-JIT recorder (off by default).
/// `thread_gpa` is the process allocator, which is thread-safe: `aio`'s
/// workers allocate from it (`gpa` may be the `--mem-stats` tracker, which
/// is not).
fn runSource(gpa: std.mem.Allocator, thread_gpa: std.mem.Allocator, io: mahina.io.Io, name: []const u8, source: [:0]const u8, topts: TraceOpts, env_map: *std.process.Environ.Map, argv: []const []const u8) u8 {
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    // --- parse ---
    var tree = mahina.parser.parse(gpa, source, &diags) catch |err| {
        reportDiagnostics(name, &diags);
        mahina.io.eprint("mahina: error: parse failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer tree.deinit();
    if (diags.hasErrors()) {
        reportDiagnostics(name, &diags);
        return 1;
    }

    // The VM owns the heap that string constants are interned into, so it must
    // outlive the chunk. Bring it up before compiling.
    var vm = mahina.interp.Vm.init(gpa) catch |err| {
        mahina.io.eprint("mahina: error: vm init failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer vm.deinit();
    var real_sys = mahina.host_system.RealSystem.init(gpa, io, env_map);
    real_sys.handle_signals = true;
    defer real_sys.deinit();
    var aio_host = mahina.aio_host.AioHost.init(thread_gpa, io);
    defer aio_host.deinit();
    if (configureVm(&vm, topts, &real_sys, &aio_host, argv)) |code| return code;
    const pkg_cache_root = pkgCacheDir(gpa, env_map);
    defer if (pkg_cache_root) |p| gpa.free(p);
    var pkg_proj = (if (std.mem.eql(u8, name, "=(command line)"))
        mahina.pkg.project.loadForCwd(gpa, io, .{ .cache_root = pkg_cache_root })
    else
        mahina.pkg.project.loadForScript(gpa, io, name, .{ .cache_root = pkg_cache_root })) catch |err| {
        mahina.io.eprint("mahina: error: failed to load project: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer pkg_proj.deinit(gpa);
    switch (pkg_proj) {
        .none => {},
        .loaded => |*p| vm.setPackageMap(p.map, p.reader()) catch |err| {
            mahina.io.eprint("mahina: error: invalid package map: {s}\n", .{@errorName(err)});
            return 1;
        },
        .err => |msg| {
            mahina.io.eprint("mahina: error: {s}\n", .{msg});
            return 1;
        },
    }

    // --- compile --- (pass the builtin globals so the unknown-global lint
    // doesn't flag `print`/`clock`).
    var chunk = mahina.compiler.compileWithOptions(gpa, vm.heap, source, tree.root, &diags, .{
        .known_globals = &mahina.interp.builtin_global_names,
        .chunk_name = name,
    }) catch |err| {
        reportDiagnostics(name, &diags);
        mahina.io.eprint("mahina: error: compile failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer chunk.deinit();
    if (diags.hasErrors()) {
        reportDiagnostics(name, &diags);
        return 1;
    }
    // Surface warnings (e.g. undefined globals) but keep running — advice, not a
    // failure. The chunk is alive (deferred deinit), so arena-owned messages are
    // valid here.
    if (diags.count() > 0) reportDiagnostics(name, &diags);

    // Standalone `mahina foo_test.mah` support (doc 96 §3.3, §3.4): zero heap
    // cost unless the script calls `require("testing")`.
    var standalone_sink = test_cli.StandaloneSink{ .io = io, .file = name };
    vm.test_config.file = name;
    vm.test_event_sink = standalone_sink.sink();

    // --- run --- (a program's `print` output reaches stdout via Vm.out == null)
    // Bracket the VM execution alone with the monotonic clock for `--time`;
    // parse/compile above and emit below are excluded.
    const exec_t0 = nativeClockNs(&clock_ctx);
    const run_outcome = vm.run(chunk.proto);
    const exec_ns: u64 = @intCast(nativeClockNs(&clock_ctx) - exec_t0);
    // Pair the wall-clock run duration with `run_cycles` (stamped inside `run`) so a
    // coverage consumer can recover the TSC frequency and render the per-class cycle
    // counts as real time. The two brackets differ only by a few call instructions —
    // negligible against a whole-program run. Harmless when coverage is off (the field
    // is only emitted with the artifact, which needs `--emit-coverage`).
    vm.trace.run_nanos = exec_ns;
    // Doc 65 §7: `os.exit` ends the program, not with a fault: the reports
    // and artifacts below still go out (`run` has unwound the stack), and the
    // status becomes the process's. C's `exit` keeps the low 8 bits.
    var status: u8 = 0;
    if (run_outcome) |_| {
        if (vm.test_summary.failed > 0) status = 1;
    } else |err| if (err == error.Exit) {
        status = @truncate(@as(u32, @bitCast(vm.exit_status)));
    } else if (err == error.Interrupted) {
        return 130;
    } else {
        // Located, Lua-style message + call chain from the un-popped frame stack.
        var fault_arena = std.heap.ArenaAllocator.init(gpa);
        defer fault_arena.deinit();
        if (vm.describeFault(err, fault_arena.allocator())) |fault| {
            // The suffix names the chunk the faulting instruction is in: the script
            // for its own code, the loaded file's path for a fault inside a
            // `require`d / `dofile`d / `load`ed chunk.
            const w = mahina.io.stderrWriter();
            mahina.repl.writeFault(w, fault, "mahina: runtime error: ") catch {};
            w.flush() catch {};
        } else |_| {
            mahina.io.eprint("mahina: runtime error: {s}\n", .{@errorName(err)});
        }
        return 1;
    }

    // --- execute-only timing (--time) --- to stderr, never interleaving stdout.
    // Deliberately free of coverage accounting so the number is a clean measure of
    // the run (add --jit-coverage explicitly to also get the split).
    if (topts.time) {
        mahina.io.eprint("mahina: executed in {d} ns ({d:.3} ms)\n", .{ exec_ns, @as(f64, @floatFromInt(exec_ns)) / 1e6 });
    }

    // --- the glue census (--glue-census) --- to stderr. The chunk is still
    // alive, so every loop's `proto.name` is valid.
    if (vm.trace.glue != null) {
        mahina.io.flush();
        const w = mahina.io.stderrWriter();
        vm.trace.writeGlueCensus(w);
        w.flush() catch {};
    }

    // --- JIT coverage output --- to stderr. `--jit-stats` prints the full block
    // (event counters + iteration split + per-anchor table); `--jit-coverage`
    // prints just the one-line summary, unless --jit-stats already covers it. The
    // chunk is still alive, so every anchor's `proto.name` is valid.
    if (topts.jit_stats) {
        const w = mahina.io.stderrWriter();
        mahina.trace.writeJitStats(w, &vm.trace, true) catch {};
        w.flush() catch {};
    } else if (topts.jit_counters) {
        const w = mahina.io.stderrWriter();
        w.writeAll("mahina: JIT counters\n") catch {};
        mahina.trace.writeJitCounters(w, &vm.trace) catch {};
        if (topts.jit_coverage) mahina.trace.writeJitStats(w, &vm.trace, false) catch {};
        w.flush() catch {};
    } else if (topts.jit_coverage) {
        const w = mahina.io.stderrWriter();
        mahina.trace.writeJitStats(w, &vm.trace, false) catch {};
        w.flush() catch {};
    }

    // --- dump recorded traces (--dump-traces) --- to stderr, so they never
    // interleave with the program's stdout. The chunk is still alive here (its
    // `deinit` is deferred), so each trace's `anchor.proto` is valid.
    if (topts.dump) dumpTraces(&vm);

    // --- dump trace-opportunity report (--trace-opportunities) --- to stderr.
    // Each cached trace is analysed for waste signatures; findings are printed
    // inline after the trace IR if --dump-traces is also active, or standalone.
    if (topts.opportunities) dumpOpportunities(&vm);

    // --- dump compiled machine code (--dump-native) --- to stderr. Resolves each
    // trace's native compilation (forcing any not yet attempted), then hexdumps the
    // emitted bytes or reports the `unsupported` verdict. The chunk is still alive,
    // so each trace (and its anchor proto) is valid.
    if (topts.dump_native) dumpNative(&vm);

    // --- dump the abort log (--dump-aborts) --- to stderr. Shows every loop that
    // could not be traced, deduped by (anchor, reason, opcode) with a recurrence
    // count, so a program stuck on tier-0 reveals exactly what blocks tiering.
    if (topts.dump_aborts) dumpAborts(&vm);

    // --- emit serialized traces (--emit-traces <file>) --- the chunk is still
    // alive, so every trace's `anchor.proto` (and its `id`) is valid.
    if (topts.emit_path) |path| {
        emitTraces(gpa, io, path, &vm) catch |err| {
            mahina.io.eprint("mahina: error: --emit-traces '{s}': {s}\n", .{ path, @errorName(err) });
            return 1;
        };
    }

    // --- emit a keyframe snapshot (--emit-keyframe <file>) --- the VM is still
    // alive, so the reachable heap graph (and the live string bytes it borrows)
    // is valid. Independent of tracing.
    if (topts.keyframe_path) |path| {
        emitKeyframe(gpa, io, path, &vm) catch |err| {
            mahina.io.eprint("mahina: error: --emit-keyframe '{s}': {s}\n", .{ path, @errorName(err) });
            return 1;
        };
    }

    // --- emit the recorded effect log (--emit-effects <file>) --- the VM ran in
    // `record` mode, so `effect_log` holds every nondeterministic input in order.
    if (topts.effects_path) |path| {
        emitEffects(gpa, io, path, &vm) catch |err| {
            mahina.io.eprint("mahina: error: --emit-effects '{s}': {s}\n", .{ path, @errorName(err) });
            return 1;
        };
    }

    // --- emit the JIT coverage artifact (--emit-coverage <file>) --- the VM ran
    // with `config.coverage` on, so the aggregate/per-anchor accounting is live.
    if (topts.coverage_path) |path| {
        emitCoverage(gpa, io, path, &vm) catch |err| {
            mahina.io.eprint("mahina: error: --emit-coverage '{s}': {s}\n", .{ path, @errorName(err) });
            return 1;
        };
    }
    return status;
}

/// The native monotonic clock backing `clock()`, injected with `Vm.setClockSource`.
/// The VM core stays platform-agnostic (it only sees the function pointer).
/// `ctx` is unused — the OS clock needs no state — so it points at a throwaway byte.
var clock_ctx: u8 = 0;

fn nativeClockNs(_: *anyopaque) i64 {
    return mahina.io.monotonicNs();
}

/// The native seed source backing `random()`, injected as `Vm.random_seed_source`.
/// The VM owns the PRNG; the host supplies only the single nondeterministic seed —
/// here, 8 bytes of OS entropy. `ctx` is unused (no state), so it points at a
/// throwaway byte, mirroring `clock_ctx`.
var rng_ctx: u8 = 0;

fn nativeRandomSeed(_: *anyopaque) u64 {
    var bytes: [8]u8 = undefined;
    mahina.io.hostEntropy(&bytes);
    return std.mem.readInt(u64, &bytes, .little);
}

/// Serialize a whole-VM keyframe snapshot to `path` (binschema wire format).
fn emitKeyframe(gpa: std.mem.Allocator, io: mahina.io.Io, path: []const u8, vm: *mahina.interp.Vm) !void {
    const bytes = try mahina.keyframeser.encodeSnapshot(gpa, vm);
    defer gpa.free(bytes);
    try mahina.io.writeFile(io, path, bytes);
    mahina.io.eprint("mahina: wrote keyframe snapshot, {d} bytes → {s}\n", .{ bytes.len, path });
}

/// Serialize the recorded nondeterministic-input effect log to `path` (binschema
/// wire format). Mirrors `emitKeyframe`; the VM must have run in `record` mode.
fn emitEffects(gpa: std.mem.Allocator, io: mahina.io.Io, path: []const u8, vm: *mahina.interp.Vm) !void {
    const bytes = try mahina.effectser.encodeFile(gpa, vm.effect_log);
    defer gpa.free(bytes);
    try mahina.io.writeFile(io, path, bytes);
    mahina.io.eprint("mahina: wrote effect log, {d} effect(s), {d} bytes → {s}\n", .{ vm.effect_log.len(), bytes.len, path });
}

/// Serialize the JIT execution-coverage artifact to `path` (binschema wire format).
/// Mirrors `emitTraces`; the VM must have run with `config.coverage` on (implied by
/// `--emit-coverage`), else the aggregates/anchors are all zero.
fn emitCoverage(gpa: std.mem.Allocator, io: mahina.io.Io, path: []const u8, vm: *mahina.interp.Vm) !void {
    const bytes = try mahina.coverageser.encodeState(gpa, &vm.trace);
    defer gpa.free(bytes);
    try mahina.io.writeFile(io, path, bytes);
    mahina.io.eprint("mahina: wrote JIT coverage, {d} anchor(s), {d} bytes → {s}\n", .{ vm.trace.coverage.count(), bytes.len, path });
}

/// Serialize the recorded trace cache to `path` (binschema wire format).
fn emitTraces(gpa: std.mem.Allocator, io: mahina.io.Io, path: []const u8, vm: *mahina.interp.Vm) !void {
    const bytes = try vm.trace.encodeTraceFile(gpa);
    defer gpa.free(bytes);
    try mahina.io.writeFile(io, path, bytes);
    mahina.io.eprint("mahina: wrote {d} trace(s), {d} bytes → {s}\n", .{ vm.trace.registry.cache.items.len, bytes.len, path });
}

/// Disassemble every cached trace to stderr (for `--dump-traces`).
/// Dump the recording abort log (`--dump-aborts`) to stderr: one aggregated row
/// per `(anchor, reason, opcode)`, sorted by recurrence count. A program that
/// stays on tier-0 names exactly which loop blocks tiering and why.
fn dumpAborts(vm: *mahina.interp.Vm) void {
    const w = mahina.io.stderrWriter();
    const rows = vm.trace.abort_log.items;
    if (rows.len == 0) {
        w.print("mahina: no recording aborts\n", .{}) catch {};
    } else {
        w.print("mahina: {d} distinct recording-abort site(s)\n", .{rows.len}) catch {};
        mahina.trace.writeAborts(w, rows, &vm.trace.frame_anchors) catch {};
    }
    w.flush() catch {};
}

fn dumpTraces(vm: *mahina.interp.Vm) void {
    const w = mahina.io.stderrWriter();
    if (vm.trace.registry.cache.items.len == 0) {
        w.print("mahina: no traces recorded\n", .{}) catch {};
    } else {
        w.print("mahina: {d} trace(s) recorded\n", .{vm.trace.registry.cache.items.len}) catch {};
        for (vm.trace.registry.cache.items) |t| {
            mahina.trace.writeTrace(w, t) catch {};
        }
    }
    w.flush() catch {};
}

/// Run the trace-opportunity detector on every cached trace and print findings to
/// stderr (for `--trace-opportunities`).
fn dumpOpportunities(vm: *mahina.interp.Vm) void {
    const gpa = vm.gpa;
    const w = mahina.io.stderrWriter();
    if (vm.trace.registry.cache.items.len == 0) {
        w.print("mahina: (no traces — cannot run opportunity detector)\n", .{}) catch {};
        w.flush() catch {};
        return;
    }

    var total: usize = 0;
    for (vm.trace.registry.cache.items) |t| {
        const findings = mahina.troptdiag.analyze(gpa, &t.code) catch {
            w.print("mahina: error: opportunity analysis OOM\n", .{}) catch {};
            w.flush() catch {};
            return;
        };
        defer mahina.troptdiag.deinitFindings(gpa, findings);

        mahina.trace.writeTraceName(w, t) catch {};
        w.writeAll("  waste opportunities:\n") catch {};
        mahina.troptdiag.writeFindings(w, &t.code, findings) catch {};
        total += findings.len;
    }
    w.print("mahina: {d} waste signature(s) across {d} trace(s)\n", .{ total, vm.trace.registry.cache.items.len }) catch {};
    w.flush() catch {};
}

/// Dump every cached trace's tier-1b native compilation to stderr (for
/// `--dump-native`). Resolves each trace's `NativeState` (compiling any not yet
/// attempted), then hexdumps the emitted machine code or reports that the trace
/// fell outside the proven int/bool subset and runs on tier-1a.
fn dumpNative(vm: *mahina.interp.Vm) void {
    const w = mahina.io.stderrWriter();
    const items = vm.trace.registry.cache.items;
    if (items.len == 0) {
        w.print("mahina: no traces recorded\n", .{}) catch {};
        w.flush() catch {};
        return;
    }
    w.print("mahina: native codegen for {d} trace(s)\n", .{items.len}) catch {};
    for (items, 0..) |t, i| {
        if (vm.trace.nativeFor(t)) |ct| {
            const code = ct.page.code;
            w.print("trace #{d}: compiled, {d} bytes of x86-64, inputs={d}/{d}\n", .{
                i, code.len, t.code.inputs.len, mahina.trace.MAX_TRACE_INPUTS,
            }) catch {};
            var off: usize = 0;
            while (off < code.len) : (off += 16) {
                w.print("  {x:0>4}: ", .{off}) catch {};
                const end = @min(off + 16, code.len);
                for (code[off..end]) |b| w.print("{x:0>2} ", .{b}) catch {};
                w.print("\n", .{}) catch {};
            }
        } else {
            w.print("trace #{d}: unsupported — runs on the tier-1a interpreter, inputs={d}/{d}\n", .{
                i, t.code.inputs.len, mahina.trace.MAX_TRACE_INPUTS,
            }) catch {};
        }
    }
    w.flush() catch {};
}

/// Print every recorded diagnostic to stderr, one per line, with its 1-based
/// source line. v1 messages are static strings (see diag.zig).
fn reportDiagnostics(name: []const u8, diags: *const Diagnostics) void {
    for (diags.list.items) |d| {
        mahina.io.eprint("{s}:{d}: {s}: {s}\n", .{
            name,
            d.line,
            @tagName(d.severity),
            d.message,
        });
    }
}

test "cli smoke" {
    // Keep the CLI module's test target non-empty so `zig build test` covers it.
    // The end-to-end run path is covered by the interp/compiler test suites,
    // which exercise parse → compile → run against an in-memory output sink.
    try std.testing.expectEqual(@as(u64, 5), mahina.dispatch.run(5));
}

test {
    _ = viz_server;
    _ = fmt_cli;
    _ = test_cli;
    _ = pkg_http;
    _ = pkg_registry;
    _ = pkg_pack;
    _ = pkg_cli;
    _ = self_update;
    _ = @import("pkg_cli_test.zig");
    _ = @import("pkg_publish_test.zig");
}
