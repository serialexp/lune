//! mahina — the library root module.
//!
//! Public surface of the VM core. Phase 0 is scaffolding only: this exposes a
//! version string and the threaded-dispatch smoke test. Real subsystems (value
//! model, lexer, parser, bytecode, interpreter, trace recorder, …) attach here
//! as the build phases land. See docs/design/00-architecture.md.

const std = @import("std");

/// Project version: build.zig.zon's `.version`.
pub const version: []const u8 = @import("build_options").version;
/// The commit the build is from, when the builder passed `-Dversion-commit`
/// (the release CLIs do); null for a plain local build.
pub const version_commit: ?[]const u8 = @import("build_options").version_commit;

/// Phase 0 dispatch smoke test (threaded `@call(.always_tail)`).
pub const dispatch = @import("dispatch.zig");

/// Phase 1 — value & object model and numeric semantics.
pub const object = @import("object.zig");
pub const value = @import("value.zig");
pub const regwindow = @import("regwindow.zig");
pub const arith = @import("arith.zig");
/// Lua's numeral grammar — literals, `tonumber`, `file:read("n")`.
pub const numeral = @import("numeral.zig");

/// Memory accounting — the `TrackingAllocator` wrapper + allocation discipline.
pub const mem = @import("mem.zig");

/// Byte-slice equality without std's slow long-slice codegen.
pub const bytes = @import("bytes.zig");
/// Coroutine stacks and execution contexts (doc 73).
pub const coroutine = @import("coroutine.zig");
/// Resumable natives' activations (doc 68 §5.1).
pub const native_act = @import("native_act.zig");
/// The source formatter's document algebra and printer (doc 83 §4.3).
pub const format_doc = @import("format_doc.zig");
/// Which comments go with which code, for the formatter (doc 83 §5).
pub const format_comments = @import("format_comments.zig");
/// The source formatter (doc 83).
pub const format = @import("format.zig");

/// Diagnostic / CLI I/O — the single wrapper around the churny `std.Io` writer
/// API and `Value` text rendering.
pub const io = @import("io.zig");
/// The host system seam (doc 65 §5) and its real-OS implementation (not
/// referenced by the wasm build).
pub const system = @import("system.zig");
pub const host_system = @import("host_system.zig");
pub const proc_host = @import("proc_host.zig");
/// The REPL (doc 75 §6): the session logic and the line editor under it.
pub const lineedit = @import("lineedit.zig");
pub const repl = @import("repl.zig");
/// The CLI's `aio` host (doc 73 §7.6): worker threads and timers.
pub const aio_host = @import("aio_host.zig");
/// The wasm playground's `aio` host: sleeps on a virtual clock.
pub const aio_virtual = @import("aio_virtual.zig");
/// Calendar arithmetic and `strftime` (`os.date`/`os.time`), and the local
/// zone from TZif / POSIX `TZ` (the host's `localZone`).
pub const datetime = @import("datetime.zig");
pub const tzif = @import("tzif.zig");

/// Program-relative file paths (the visualiser's files, `mahina viz`).
pub const relpath = @import("relpath.zig");

/// Phase 2 — front end: lexer, AST, parser.
pub const diag = @import("diag.zig");
pub const token = @import("token.zig");
pub const lexer = @import("lexer.zig");
pub const ast = @import("ast.zig");
pub const parser = @import("parser.zig");
/// Name resolution (doc 74 §6.3): the one scoping model the compiler and the
/// language server share.
pub const resolve = @import("resolve.zig");
/// Doc 92 §5: VM-core package map and path-resolution rules (wasm-clean).
pub const pkg_map = @import("pkg_map.zig");
/// Doc 92 §5.2, §5.6: Shared `require` resolver used by both runtime and LSP (wasm-clean).
pub const pkg_resolve = @import("pkg_resolve.zig");
/// Doc 92: package manifests, versions, and lockfiles (shared by CLI and LSP).
pub const pkg = @import("pkg.zig");
/// Doc 74: the language server (positions, JSON-RPC framing, the sans-IO core).
pub const lsp = @import("lsp.zig");
/// Doc 86: the debugger core (sessions, breakpoints, stepping), sans-IO.
pub const debug = @import("debug.zig");
/// Doc 86 §8: the debug adapter protocol server (`mahina dap`).
pub const dap = @import("dap.zig");

/// Phase 3 — runtime heap objects + bytecode ISA + tier-0 interpreter.
pub const string = @import("string.zig");
pub const bytes_obj = @import("bytes_obj.zig");
pub const array = @import("array.zig");
/// The owned hash part backing `Table.hash` (doc 49) — extern layout for the
/// JIT's inline HREFK access.
pub const hash_part = @import("hash_part.zig");
pub const table = @import("table.zig");
pub const function = @import("function.zig");
pub const gc = @import("gc.zig");
pub const bytecode = @import("bytecode.zig");
/// Doc 58 §4.8: bytecode dominator tree (closed-SCC owner election).
pub const bc_dom = @import("bc_dom.zig");
pub const compiler = @import("compiler.zig");
pub const interp = @import("interp.zig");

/// Standard library — one module per Lua-shaped library. Each owns its native fn
/// bodies plus a `natives`/`constants` registry slice that `interp.base_natives`
/// concatenates, so library code stays out of the interpreter core. Re-exported
/// here so `zig build test` analyses and runs each library's unit tests.
pub const stdlib_math = @import("stdlib/math.zig");
pub const rng = @import("rng.zig");
pub const glob = @import("glob.zig");
pub const stdlib_rng = @import("stdlib/rng.zig");
pub const stdlib_fs = @import("stdlib/fs.zig");
pub const stdlib_table = @import("stdlib/table.zig");
pub const stdlib_json = @import("stdlib/json.zig");
pub const stdlib_base = @import("stdlib/base.zig");
pub const stdlib_basic = @import("stdlib/basic.zig");
pub const stdlib_string = @import("stdlib/string.zig");
pub const stdlib_bytes = @import("stdlib/bytes.zig");
pub const stdlib_pattern = @import("stdlib/pattern.zig");
/// Pure, host-free regular expression engine (doc 96 §1).
pub const regex = @import("regex.zig");
/// GC heap object & per-VM LRU cache for compiled regexes (doc 96 §1.6).
pub const regex_obj = @import("regex_obj.zig");
pub const stdlib_regex = @import("stdlib/regex.zig");
pub const stdlib_testing = @import("stdlib/testing.zig");
pub const test_record = @import("test_record.zig");
/// Exact binary64 → decimal conversion backing `string.format`'s `%f`/`%e`/`%g`.
pub const stdlib_decimal = @import("stdlib/decimal.zig");

/// Phase 5 — hot-path detection + trace recorder (records IR; tier-0 executes).
pub const trace = @import("trace.zig");

/// Compile-gated live JIT debug logging (`-Djit-debug` + `--jit-debug`).
pub const jitdbg = @import("jitdbg.zig");

/// Keeps std's stack unwinder out of JIT code: the executable-range registry
/// and the `debug.SelfInfo` a root installs (`pub const debug =
/// mahina.jit_unwind.debug;`). Its own module; see `src/jit_unwind.zig`.
pub const jit_unwind = @import("jit_unwind");

/// Phase 6 — tier-1a trace IR-interpreter (executes recorded traces; deopts to
/// tier-0 on a guard failure).
pub const irinterp = @import("irinterp.zig");

/// Phase 8 — tier-1b native codegen: a hand-rolled x86-64 encoder (`x64`) and the
/// integer-trace machine-code compiler (`nativegen`). CLI/native-only — its
/// OS-specific bits are comptime-gated to x86-64 Linux (inert elsewhere, incl. wasm).
pub const x64 = @import("x64.zig");
pub const nativegen = @import("nativegen.zig");

/// Phase 7 (trace-iteration animation) — in-memory trace **execution log**: per
/// entry/exit-ramp events the IR-interpreter emits for the visualizer. Off the JIT
/// path (the executor is comptime-specialized).
pub const execlog = @import("execlog.zig");

/// Phase 6b — trace optimizer (constant folding / CSE / dead-code elimination;
/// rewrite passes run once at commit time).
pub const tropt = @import("tropt.zig");

/// Trace-opportunity detector — a deterministic analysis pass over an optimized
/// trace that scores it against a catalog of waste signatures (dead carried phis,
/// duplicate carries, …). Pure detection, no transforms.
pub const troptdiag = @import("troptdiag.zig");

/// Phase 5b — trace serialization: maps a committed `trace.Trace` to/from its
/// on-disk wire form via the vendored, generated binschema codec.
pub const traceser = @import("traceser.zig");

/// Phase 7 v2 (F2a) — keyframe snapshot serialization: maps a live VM's
/// reachable heap graph + roots to its on-disk snapshot form (shares the
/// generated binschema codec with `traceser`).
pub const keyframeser = @import("keyframeser.zig");

/// Phase 7 v2 (F2d) — effect-log serialization: maps a VM's recorded
/// nondeterministic inputs (`interp.Effect`) to/from their on-disk form (shares
/// the generated binschema codec with `traceser`/`keyframeser`).
pub const effectser = @import("effectser.zig");
/// The in-memory effect log (`Vm.effect_log`): entries, and the bytes of
/// `b`-mode read results (doc 65 §4.2).
pub const effectlog = @import("effectlog.zig");
/// Doc 86 §9.6: a debug session's host records.
pub const hostrec = @import("hostrec.zig");
/// Doc 86 §9.6: what an embedding host does to a VM.
pub const hostops = @import("hostops.zig");
/// Doc 86 §9.6: a scratch VM's object-id index.
pub const idindex = @import("idindex.zig");
/// Doc 86 §9.6: performing host records on a scratch VM.
pub const hostreplay = @import("hostreplay.zig");

/// Phase 7 (trace-iteration animation) — execution-log serialization: maps the
/// IR-interpreter's per-trace execution logs (`execlog.TraceExecLog`) to/from their
/// on-disk form (fourth record family; shares the generated binschema codec).
pub const execlogser = @import("execlogser.zig");

/// JIT coverage serialization: maps `trace.TraceState`'s execution-coverage
/// accounting (aggregate native-vs-tier-0 split by iterations + TSC time, event
/// counters, per-anchor breakdown) to its on-disk form (fifth record family;
/// shares the generated binschema codec). An observation artifact for the viz.
pub const coverageser = @import("coverageser.zig");

/// Re-exports for ergonomic access.
pub const Value = value.Value;
pub const GcHeader = object.GcHeader;

test {
    _ = @import("bc_names.zig");
    // Pull in tests from referenced files.
    _ = dispatch;
    _ = object;
    _ = value;
    _ = regwindow;
    _ = arith;
    _ = numeral;
    _ = mem;
    _ = io;
    _ = system;
    _ = host_system;
    _ = @import("fs_host.zig");
    _ = @import("proc_wait.zig");
    _ = @import("proc_host.zig");
    _ = lineedit;
    _ = repl;
    _ = aio_host;
    _ = aio_virtual;
    _ = @import("file.zig");
    _ = rng;
    _ = glob;
    _ = @import("coroutine.zig");
    _ = native_act;
    _ = format_doc;
    _ = format_comments;
    _ = format;
    _ = @import("format_gate_test.zig");
    _ = @import("stack_mem.zig");
    _ = datetime;
    _ = tzif;
    _ = relpath;
    _ = diag;
    _ = token;
    _ = lexer;
    _ = ast;
    _ = parser;
    _ = resolve;
    _ = pkg_map;
    _ = pkg_resolve;
    _ = pkg;
    _ = @import("interp_pkg_require_test.zig");
    _ = @import("pkg_replay_test.zig");
    _ = @import("pkg_resolve_equiv_test.zig");
    _ = lsp;
    _ = debug;
    _ = dap;
    _ = @import("strlit.zig");
    _ = string;
    _ = bytes_obj;
    _ = stdlib_bytes;
    _ = array;
    _ = table;
    _ = function;
    _ = gc;
    _ = bytecode;
    _ = compiler;
    _ = interp;
    _ = regex;
    _ = @import("interp_regex_test.zig");
    _ = trace;
    _ = @import("trace_candidate.zig");
    _ = @import("trace_finalize_test.zig");
    _ = @import("interp_meta_trace_test.zig");
    _ = @import("trace_snapshot.zig");
    _ = @import("bc_liveness.zig");
    _ = bc_dom;
    _ = jitdbg;
    _ = irinterp;
    _ = x64;
    _ = nativegen;
    _ = execlog;
    _ = tropt;
    _ = troptdiag;
    _ = traceser;
    _ = keyframeser;
    _ = effectser;
    _ = effectlog;
    _ = hostrec;
    _ = hostops;
    _ = idindex;
    _ = hostreplay;
    _ = execlogser;
    _ = coverageser;
}
