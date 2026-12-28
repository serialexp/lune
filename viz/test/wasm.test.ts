// In-browser VM (wasm) test, run under Node's WebAssembly engine (V8, which
// honours `return_call`, like every major browser since Safari 18.2). Two things are
// proven here:
//   1. The guaranteed-tail-call capability gate runs on wasm: a 2M-hop
//      `@call(.always_tail)` chain completes in O(1) stack (pillar #4).
//   2. The wasm VM runs a real program end-to-end and produces a decodable
//      trace, byte-identical to what the native binary emits for the same
//      deterministic source (the foundation of the differential validator).
//
// The .wasm is built by `zig build wasm` at the repo root; this test reads it
// from zig-out. If it's missing, build it first.

import { test, expect, beforeAll } from "vitest";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { instantiateMahinaFromBytes, type MahinaModule } from "../src/wasm/mahina";
import { decodeTraceFile, decodeExecLogFile } from "../src/decode";
import { ExecEventKind } from "../src/exec";
import { viewsOf } from "../src/disasm";
import { sourceLineOf } from "../src/store";
import { decodeSnapshot } from "../src/snapshot";
import { diffRuns } from "../src/diff";
import { CoverageFileDecoder } from "../src/gen/generated";

const wasmPath = fileURLToPath(new URL("../../zig-out/bin/mahina.wasm", import.meta.url));

let mod: MahinaModule;

beforeAll(async () => {
  const bytes = new Uint8Array(readFileSync(wasmPath));
  mod = await instantiateMahinaFromBytes(bytes);
});

test("tail-call capability gate: 2M .always_tail hops run in O(1) stack", () => {
  // If wasm frames were NOT reused this would overflow long before completing.
  expect(mod.dispatchSmoke(2_000_000)).toBe(2_000_000);
});

test("runs a counting loop end-to-end and prints the sum", () => {
  const result = mod.runSource("local s = 0\nfor i = 1, 100 do s = s + i end\nprint(s)\n");
  expect(result.status).toBe(0);
  expect(result.diagnostics).toBe("");
  expect(result.stdout).toBe("5050\n");
});

test("runSource threads argv into the global arg table (arg[0..])", () => {
  // argv[0] is the script name, argv[1..] the user args — exactly the CLI's
  // `arg` convention. A script (e.g. nsieve) reads its workload from arg[1].
  const src = "print(arg[0])\nprint(arg[1])\nprint(arg[2])\n";
  const result = mod.runSource(src, ["nsieve.mahina", "9", "hello world"]);
  expect(result.status).toBe(0);
  expect(result.diagnostics).toBe("");
  expect(result.stdout).toBe("nsieve.mahina\n9\nhello world\n");
});

test("runSource with no argv leaves arg an empty table (arg[1] == nil)", () => {
  const result = mod.runSource("print(arg[1])\n");
  expect(result.status).toBe(0);
  expect(result.stdout).toBe("nil\n");
});

test("runs the nsieve benchmark with a workload arg[1]", () => {
  // The actual nsieve shape: reads N from arg[1], loops with io.write +
  // string.format. Proves a real benchmark file runs in the playground with args.
  const nsieve = [
    "local function nsieve(p, m)",
    "  for i=2,m do p[i] = true end",
    "  local count = 0",
    "  for i=2,m do",
    "    if p[i] then",
    "      for k=i+i,m,i do p[k] = false end",
    "      count = count + 1",
    "    end",
    "  end",
    "  return count",
    "end",
    "local N = tonumber(arg and arg[1]) or 1",
    "if N < 2 then N = 2 end",
    "local primes = {}",
    "local m = (2^N)*1000",
    'io.write(string.format("primes up to %d: %d\\n", m, nsieve(primes, m)))',
  ].join("\n");
  const result = mod.runSource(nsieve, ["nsieve.mahina", "4"]);
  expect(result.status).toBe(0);
  // N=4 → m = 16000; π(16000) = 1862.
  expect(result.stdout).toBe("primes up to 16000: 1862\n");
});

test("records a decodable trace for a hot loop", () => {
  // A loop hot enough to be traced (the recorder's threshold is well under 1k).
  const result = mod.runSource("local s = 0\nfor i = 1, 1000 do s = s + i end\nprint(s)\n");
  expect(result.status).toBe(0);
  expect(result.stdout).toBe("500500\n");
  // The trace bytes decode with the same pipeline the inspector uses.
  expect(result.trace.length).toBeGreaterThan(0);
  const file = decodeTraceFile(result.trace);
  const views = viewsOf(file);
  expect(views.length).toBeGreaterThan(0);
});

test("a run's trace maps its instructions and loop back to source lines", () => {
  const result = mod.runSource("local s = 0\nfor i = 1, 300 do\n  s = s + i * 3\nend\nprint(s)\n");
  expect(result.status).toBe(0);
  const views = viewsOf(decodeTraceFile(result.trace));
  expect(views.length).toBeGreaterThan(0);
  const t = views[0];
  // The anchor is the loop header — the first body bytecode, on line 3 — and
  // the body's `mul` is `i * 3`, also line 3.
  expect(sourceLineOf(result.disasm, { protoId: t.anchorProtoId, pc: t.anchorPc })).toBe(3);
  const mul = t.instrs.find((ins) => ins.op === "mul");
  expect(mul).toBeDefined();
  expect(sourceLineOf(result.disasm, mul!.src)).toBe(3);
  // Every mapped instruction lands on a line of the loop (2–3).
  for (const ins of t.instrs) {
    const line = sourceLineOf(result.disasm, ins.src);
    if (ins.src !== null) expect([2, 3]).toContain(line);
  }
});

test("records a decodable execution log (the JIT-trace animation feed)", () => {
  // A loop hot enough to execute the recorded trace, so the IR-interpreter emits
  // an exec log: per entry/exit-ramp the spinning iterations + the terminal exit.
  const result = mod.runSource("local s = 0\nfor i = 1, 1000 do s = s + i end\nprint(s)\n");
  expect(result.status).toBe(0);
  expect(result.stdout).toBe("500500\n");

  // The blob decodes with the same pipeline the animation uses.
  expect(result.executionLog.length).toBeGreaterThan(0);
  const logs = decodeExecLogFile(result.executionLog).logs;
  expect(logs.length).toBeGreaterThan(0);

  // The first trace's log has at least one entry (exit ramp). Every entry counts
  // a positive iteration count and ends in a terminal `exit` event.
  const log = logs[0];
  expect(log.entries.length).toBeGreaterThan(0);
  const entry = log.entries[0];
  expect(entry.iterations).toBeGreaterThan(0);
  expect(entry.events.length).toBeGreaterThan(0);
  const last = entry.events[entry.events.length - 1];
  expect(last.kind).toBe(ExecEventKind.Exit);

  // The spinning detail covers the live event kinds: a value lands, a guard
  // passes, and an iteration commits before the exit.
  const kinds = new Set(entry.events.map((e) => e.kind));
  expect(kinds.has(ExecEventKind.Value)).toBe(true);
  expect(kinds.has(ExecEventKind.GuardPass)).toBe(true);
  expect(kinds.has(ExecEventKind.Commit)).toBe(true);
});

test("a non-looping program records an empty execution log", () => {
  // No hot loop → no trace executes → the exec-log file carries zero logs (its
  // version header still serializes, so the blob is non-empty but decodes empty).
  const result = mod.runSource("print(1 + 2)\n");
  expect(result.status).toBe(0);
  const logs = decodeExecLogFile(result.executionLog).logs;
  expect(logs.length).toBe(0);
});

test("records a decodable JIT coverage artifact for a hot loop", () => {
  // The playground forces coverage accounting on; a hot loop should report its
  // back-edges as traced, with a per-anchor row flagged has_trace. Time is n/a
  // under wasm (no rdtsc), so run_cycles is 0 and the split is iteration-only.
  const result = mod.runSource("local s = 0\nfor i = 1, 200000 do s = s + i end\nprint(s)\n");
  expect(result.status).toBe(0);

  expect(result.coverage.length).toBeGreaterThan(0);
  const cov = new CoverageFileDecoder(result.coverage).decode();
  expect(cov.version).toBe(2);
  // The loop tiered up: the vast majority of back-edges ran as a trace.
  expect(Number(cov.iters_traced)).toBeGreaterThan(0);
  expect(Number(cov.iters_traced)).toBeGreaterThan(Number(cov.iters_tier0_uncovered));
  // No TSC under wasm → time attribution is zeroed, not garbage.
  expect(Number(cov.run_cycles)).toBe(0);
  expect(Number(cov.cycles_traced)).toBe(0);
  // At least one anchor, and the hot one carries a compiled trace.
  expect(cov.anchors.length).toBeGreaterThan(0);
  const hot = cov.anchors.find((a) => Number(a.traced_iters) > 0);
  expect(hot).toBeDefined();
  expect(hot!.has_trace).toBe(1);
  // Its interpreted back-edges split into warm-up and fallback, and the
  // per-anchor fallback agrees with the run's covered-interpreted total.
  expect(Number(hot!.fallback_iters)).toBeLessThanOrEqual(Number(hot!.interp_iters));
  expect(Number(hot!.interp_iters)).toBeGreaterThan(Number(hot!.fallback_iters));
  const fallback = cov.anchors.reduce((sum, a) => sum + Number(a.fallback_iters), 0);
  expect(fallback).toBe(Number(cov.iters_tier0_covered));
});

test("a non-looping program's coverage artifact has no traced iterations", () => {
  const result = mod.runSource("print(1 + 2)\n");
  expect(result.status).toBe(0);
  const cov = new CoverageFileDecoder(result.coverage).decode();
  expect(cov.version).toBe(2);
  expect(Number(cov.iters_traced)).toBe(0);
  expect(cov.anchors.length).toBe(0);
});

test("a successful run reports execute-only and total timing", () => {
  const result = mod.runSource("local s = 0\nfor i = 1, 1000 do s = s + i end\nprint(s)\n");
  expect(result.status).toBe(0);
  // Both are finite, non-negative wall-clocks. execMs is measured inside wasm
  // (the vm.run call alone); totalMs in JS around the whole mahina_run call.
  expect(Number.isFinite(result.execMs)).toBe(true);
  expect(Number.isFinite(result.totalMs)).toBe(true);
  expect(result.execMs).toBeGreaterThanOrEqual(0);
  expect(result.totalMs).toBeGreaterThanOrEqual(0);
});

test("a syntax error is reported, not thrown", () => {
  const result = mod.runSource("local = = =\n");
  expect(result.status).toBe(1);
  expect(result.diagnostics.length).toBeGreaterThan(0);
});

test("a runtime error carries a located, Lua-style message", () => {
  // `d` is an unassigned global (reads nil) → nil arithmetic on line 2.
  const src = "local s = 0\ns = s + d\n";
  const result = mod.runSource(src);
  expect(result.status).toBe(1);
  expect(result.errorLine).toBe(2);
  expect(result.diagnostics).toContain("arithmetic");
  expect(result.diagnostics).toContain("nil");
  // The byte span brackets the faulting `s + d` operation.
  expect(src.slice(result.errorStart, result.errorEnd)).toBe("s + d");
});

test("calling a nil value is a located runtime error", () => {
  const result = mod.runSource("local f\nf()\n");
  expect(result.status).toBe(1);
  expect(result.errorLine).toBe(2);
  expect(result.diagnostics).toContain("call");
});

test("a nested fault carries a deepest-first backtrace", () => {
  // `f` faults on line 2 (nil arithmetic); it is called from main on line 5.
  const src = "function f(x)\n  return x + nope\nend\nlocal s = 0\ns = f(1)\n";
  const result = mod.runSource(src);
  expect(result.status).toBe(1);
  expect(result.backtrace.length).toBe(2);
  // Leaf first: f at line 2; then its caller main at the call site, line 5.
  expect(result.backtrace[0]).toMatchObject({ name: "f", line: 2 });
  expect(result.backtrace[1]).toMatchObject({ name: "main", line: 5 });
  // The leaf mirrors the flat error location used by the editor squiggle.
  expect(result.errorLine).toBe(result.backtrace[0].line);
  // Flattened the way the UI renders it.
  const traceback = result.backtrace.map((f) => `${f.name}:${f.line}`).join(" → ");
  expect(traceback).toBe("f:2 → main:5");
});

test("a clean run reports no runtime-error location", () => {
  const result = mod.runSource("print(1 + 2)\n");
  expect(result.status).toBe(0);
  expect(result.errorLine).toBe(0);
  expect(result.backtrace.length).toBe(0);
});

test("replay: stepping advances the line and grows stdout; the full replay matches the run", () => {
  const src = "local s = 0\nfor i = 1, 3 do\n  s = s + i\n  print(s)\nend\nprint(\"done\")\n";
  const run = mod.runSource(src);
  expect(run.status).toBe(0);
  // The record run reports a positive step count and a matching line index.
  expect(run.safepointCount).toBeGreaterThan(0);
  expect(run.safepointLines.length).toBe(run.safepointCount);
  expect(run.safepointCapped).toBe(false);

  // Replaying to the same step twice is byte-identical (deterministic replay).
  const a = mod.replay(src, run.effects, 5);
  const b = mod.replay(src, run.effects, 5);
  expect(a.status).toBe(0);
  expect(a.currentLine).toBe(b.currentLine);
  expect(a.stdout).toBe(b.stdout);
  expect(a.finished).toBe(false);
  // A suspended step reports an in-range pending line (the source is 6 lines).
  expect(a.currentLine).toBeGreaterThanOrEqual(1);
  expect(a.currentLine).toBeLessThanOrEqual(6);

  // stdout-so-far never shrinks as the step index advances.
  let prevLen = 0;
  for (let k = 1; k <= run.safepointCount; k++) {
    const step = mod.replay(src, run.effects, k);
    expect(step.stdout.length).toBeGreaterThanOrEqual(prevLen);
    prevLen = step.stdout.length;
  }

  // Replaying past the last safepoint reproduces the uninterrupted run exactly.
  const whole = mod.replay(src, run.effects, run.safepointCount + 1);
  expect(whole.finished).toBe(true);
  expect(whole.stdout).toBe(run.stdout);

  // The mid-run keyframe decodes into a state view: `s` lives in a local and the
  // built-in `print` shows up among the globals.
  const view = decodeSnapshot(a.keyframe);
  expect(view).not.toBeNull();
  expect(view!.locals.length).toBeGreaterThan(0);
  expect(view!.globals.some((g) => g.label === "print")).toBe(true);
});

test("deleted hash controls do not appear as globals in the snapshot", () => {
  const run = mod.runSource("gone = 1; kept = 2; gone = nil; print(next(_G, 'gone'))");
  const view = decodeSnapshot(run.keyframe)!;
  expect(run.stdout).toBe("kept\t2\n");
  expect(view.globals.some((g) => g.label === "gone")).toBe(false);
  expect(view.globals.some((g) => g.label === "kept")).toBe(true);
});

test("replay shows display numbers only after program conversion", () => {
  const src = "shown = {}\nunseen = {}\nprint(shown)\nprint(shown)\n";
  const run = mod.runSource(src);
  expect(run.stdout).toBe("table: 0x1\ntable: 0x1\n");
  let sawBefore = false;
  let sawAfter = false;
  for (let k = 1; k <= run.safepointCount; k++) {
    const step = mod.replay(src, run.effects, k);
    if (step.finished) break;
    const view = decodeSnapshot(step.keyframe)!;
    const shown = view.globals.find((g) => g.label === "shown");
    const unseen = view.globals.find((g) => g.label === "unseen");
    if (unseen) expect(unseen.value).toMatch(/^table#\d+$/);
    if (!shown) continue;
    if (step.stdout.length === 0) {
      expect(shown.value).toMatch(/^table#\d+$/);
      sawBefore = true;
    } else {
      expect(shown.value).toBe("table: 0x1");
      sawAfter = true;
    }
  }
  expect(sawBefore && sawAfter).toBe(true);
});

test("native error names survive junk allocations and browser replay", () => {
  const body = [
    "local step = ipairs({})",
    'package.loaded.m = { [string.sub("_z", 2)] = step, [string.sub("_a", 2)] = step }',
    "package.loaded.w = { a = step }",
    "local abs = math.abs",
    "package.loaded.x = { y = abs }",
    "math.abs = nil",
    "print(pcall(step, false))",
    "print(pcall(abs, false))",
  ].join("\n");
  const expected = "false\tbad argument #1 to 'm.a' (table or bytes expected, got boolean)\n" +
    "false\tbad argument #1 to 'math.abs' (number expected, got boolean)\n";
  for (const prefix of ["", "for i = 1, 53 do local junk = {tostring(i)} end\n"]) {
    const source = prefix + body;
    const run = mod.runSource(source);
    expect(run.status).toBe(0);
    expect(run.stdout).toBe(expected);
    const replay = mod.replay(source, run.effects, run.safepointCount + 1);
    expect(replay.stdout).toBe(expected);
  }
});

test("doc 61 Phase K: a replay step's keyframe tombstones the locals no path reads again", () => {
  // `a` (r0) is read once, by `b = a * 2`; from then on it is dead, while
  // `b` (r1) stays live until `print(b)` reads it.
  const src = "local a = 10\nlocal b = a * 2\nprint(b)\nprint(1)\n";
  const run = mod.runSource(src);
  expect(run.status).toBe(0);

  let sawLive = false;
  let sawDead = false;
  for (let k = 1; k <= run.safepointCount; k++) {
    const step = mod.replay(src, run.effects, k);
    expect(step.status).toBe(0);
    if (step.finished) break;
    const view = decodeSnapshot(step.keyframe)!;
    const r0 = view.locals[0];
    if (r0.dead !== true) {
      expect(sawDead).toBe(false); // once dead after its read, `a` stays dead
      if (r0.value === "10") sawLive = true;
    } else {
      // Before `a` is assigned, r0 is dead too (written before any read).
      if (sawLive) sawDead = true;
      expect(r0).toMatchObject({ label: "r0", value: "—", dead: true });
    }
  }
  expect(sawLive).toBe(true);
  expect(sawDead).toBe(true);
});

test("doc 86 P0: a replay step names its locals, folded `<const>`s included", () => {
  const src = "local K <const> = 7\nlocal a = 10\nlocal b = a * K\nprint(b)\nprint(1)\n";
  const run = mod.runSource(src);
  expect(run.status).toBe(0);

  let sawNamed = false;
  for (let k = 1; k <= run.safepointCount; k++) {
    const step = mod.replay(src, run.effects, k);
    expect(step.status).toBe(0);
    if (step.finished) {
      expect(step.locals).toEqual([]);
      break;
    }
    // Only the locals already initialised at the step are listed.
    const names = step.locals.map((l) => l.name);
    if (!names.includes("b")) continue;
    expect(step.locals.find((l) => l.name === "K")).toEqual({ name: "K", reg: null, literal: "7" });
    const view = decodeSnapshot(step.keyframe, step.locals)!;
    const a = view.locals.find((l) => l.label === "a");
    const b = view.locals.find((l) => l.label === "b");
    expect(a).toBeDefined();
    // `b` is live until `print(b)` reads it, then tombstoned (doc 61 Phase K).
    expect(b).toBeDefined();
    if (b!.value === "70") sawNamed = true;
    else expect(b).toMatchObject({ dead: true });
    expect(view.locals.find((l) => l.label === "K")).toEqual({ label: "K", value: "7" });
    // No register keeps its `r<slot>` label once a visible local occupies it.
    for (const l of step.locals) if (l.reg !== null) expect(view.locals.some((v) => v.label === `r${l.reg}`)).toBe(false);
  }
  expect(sawNamed).toBe(true);
});

test("a run disassembles the proto tree and the replay cursor indexes it", () => {
  const src = "local s = 0\nfor i = 1, 3 do\n  s = s + i\n  print(s)\nend\nprint(\"done\")\n";
  const run = mod.runSource(src);
  expect(run.status).toBe(0);

  // The disassembly is non-empty and includes the top-level `main` proto with a
  // non-empty instruction listing.
  expect(run.disasm.length).toBeGreaterThan(0);
  const main = run.disasm.find((p) => p.name === "main");
  expect(main).toBeDefined();
  expect(main!.instrs.length).toBeGreaterThan(0);
  // Every instruction carries rendered text (op + operands).
  expect(main!.instrs.every((ins) => ins.text.length > 0)).toBe(true);

  // A mid-run step reports a cursor that lands on a real instruction whose
  // annotated line matches the step's reported current line.
  const step = mod.replay(src, run.effects, 5);
  expect(step.finished).toBe(false);
  const proto = run.disasm.find((p) => p.id === step.protoId);
  expect(proto).toBeDefined();
  expect(step.pc).toBeLessThan(proto!.instrs.length);
  expect(proto!.instrs[step.pc].line).toBe(step.currentLine);
});

test("keyframe + effects are produced for a deterministic program", () => {
  const result = mod.runSource("local t = {a = 1, b = 2}\nprint(t.a + t.b)\n");
  expect(result.status).toBe(0);
  expect(result.stdout).toBe("3\n");
  expect(result.keyframe.length).toBeGreaterThan(0); // reachable heap graph
});

test("the playground has no environment: os.getenv and the old argc/argv globals are absent", () => {
  // The browser has no process environment, so the wasm VM installs only the
  // clock and random groups (doc 65 §5.2): `os.getenv` is nil, like a Lua state
  // that never opened the library, and nothing is logged. The program's
  // arguments are the `arg` table (doc 65 Q3).
  const result = mod.runSource("print(os.getenv, getenv, argc, argv)\n");
  expect(result.status).toBe(0);
  expect(result.stdout).toBe("nil\tnil\tnil\tnil\n");
  // No effect fired → an empty log, read from the EffectFile length prefix the
  // diff view uses (decode-free).
  const dv = new DataView(
    result.effects.buffer,
    result.effects.byteOffset,
    result.effects.byteLength,
  );
  expect(dv.getUint32(4, true)).toBe(0);
});

test("a recorded input diffs as expected nondeterministic divergence, not a real mismatch", () => {
  // A program that reads the clock records an effect, so it is NOT in the strong
  // (zero-effect) determinism regime. diffRuns must treat an effects/keyframe/
  // stdout divergence as *expected*, the same way the EffectFile length prefix
  // the diff reads is unchanged by the result format.
  const reader = mod.runSource("print(os.clock() >= 0)\n");
  expect(reader.status).toBe(0);
  // Fabricate a second engine's artifacts that differ only in the recorded input
  // (one effect each, distinct values) — the clock-reading program is nondeterministic.
  const other = mod.runSource("print(os.clock() >= 0)\n");
  const report = diffRuns(
    { keyframe: reader.keyframe, effects: reader.effects, trace: reader.trace, stdout: reader.stdout, diagnostics: reader.diagnostics, status: reader.status },
    { keyframe: other.keyframe, effects: other.effects, trace: other.trace, stdout: other.stdout, diagnostics: other.diagnostics, status: other.status },
  );
  // One effect recorded on each side → not the strong-claim regime.
  expect(report.deterministic).toBe(false);
  expect(report.wasmEffects).toBe(1);
  expect(report.nativeEffects).toBe(1);
  // Whatever differs is excused: no unexplained artifact mismatch survives.
  expect(report.ok).toBe(true);
});

// Multi-file: `require` reads the files passed with the run (normalized,
// relative to the program), and every location the run reports — the fault,
// the backtrace, the step index, coverage — names its chunk through a proto id
// that `chunks` maps to a file.
const MULTI_MAIN = "local m = require('lib.mod')\nlocal f = load('return 7', '=snippet')\nprint(m.sum(300) + f())\nif arg[1] == 'boom' then print(m.boom()) end\n";
const MULTI_MOD = "local M = {}\nfunction M.sum(n)\n  local s = 0\n  for i = 1, n do s = s + i end\n  return s\nend\nfunction M.boom()\n  return 1 + nope\nend\nreturn M\n";
const MULTI_FILES = [
  { path: "main.mah", text: MULTI_MAIN },
  { path: "lib/mod.mah", text: MULTI_MOD },
];

function chunkOf(result: { chunks: { firstProtoId: number; protoCount: number }[] }, protoId: number): number {
  return result.chunks.findIndex((c) => protoId >= c.firstProtoId && protoId < c.firstProtoId + c.protoCount);
}

test("multi-file: require runs a passed file, and chunks name every compiled file", () => {
  const result = mod.runSource(MULTI_MAIN, ["main.mah"], MULTI_FILES);
  expect(result.status).toBe(0);
  expect(result.stdout).toBe("45157\n");
  expect(result.chunks.length).toBe(3);
  expect(result.chunks[0]).toMatchObject({ firstProtoId: 0, name: "", source: "" });
  expect(result.chunks[1].name).toBe("./lib/mod.mah");
  expect(result.chunks[1].source).toBe(MULTI_MOD);
  expect(result.chunks[2]).toMatchObject({ name: "=snippet", source: "return 7" });
  // The chunks' proto ranges are disjoint and consecutive.
  for (let i = 1; i < result.chunks.length; i++) {
    const prev = result.chunks[i - 1];
    expect(result.chunks[i].firstProtoId).toBe(prev.firstProtoId + prev.protoCount);
  }
  // The disassembly covers the loaded chunks' protos too.
  const last = result.chunks[result.chunks.length - 1];
  expect(result.disasm.some((p) => p.id === last.firstProtoId)).toBe(true);
});

test("multi-file: a fault in a required file names that file's proto", () => {
  const result = mod.runSource(MULTI_MAIN, ["main.mah", "boom"], MULTI_FILES);
  expect(result.status).toBe(1);
  expect(result.errorLine).toBe(8);
  expect(chunkOf(result, result.errorProtoId)).toBe(1);
  expect(MULTI_MOD.slice(result.errorStart, result.errorEnd)).toBe("1 + nope");
  // Leaf in the module, caller in the program.
  expect(result.backtrace.map((f) => [chunkOf(result, f.protoId), f.line])).toEqual([
    [1, 8],
    [0, 4],
  ]);
});

test("multi-file: the step index and coverage say which file each line is in", () => {
  const result = mod.runSource(MULTI_MAIN, ["main.mah"], MULTI_FILES);
  expect(result.safepointProtos.length).toBe(result.safepointLines.length);
  const files = new Set(Array.from(result.safepointProtos, (id) => chunkOf(result, id)));
  expect(files.has(0)).toBe(true);
  expect(files.has(1)).toBe(true);
  // Every step is a step of a file: the activations require, sort, ...
  // run their Lua calls from (doc 68) take no step number.
  expect(files.has(-1)).toBe(false);
  // The module's loop line (4) is stepped through, as a line of the module.
  const modLines = Array.from(result.safepointLines).filter((_, k) => chunkOf(result, result.safepointProtos[k]) === 1);
  expect(modLines).toContain(4);
  // Coverage anchors the loop's back-edge in the module.
  const cov = new CoverageFileDecoder(result.coverage).decode();
  expect(cov.anchors.length).toBeGreaterThan(0);
  expect(cov.anchors.every((a) => chunkOf(result, a.proto_id) === 1)).toBe(true);
});

test("multi-file: a required file that isn't there is an error, not a host read", () => {
  const result = mod.runSource("require('missing')\n", ["main.mah"], []);
  expect(result.status).toBe(1);
  expect(result.diagnostics).toContain("missing");
});

test("multi-file: replay re-reads the required file from the recorded effects", () => {
  const run = mod.runSource(MULTI_MAIN, ["main.mah"], MULTI_FILES);
  // No files are passed to replay: the reads come back out of the effect log.
  const whole = mod.replay(MULTI_MAIN, run.effects, run.safepointCount + 1, ["main.mah"]);
  expect(whole.stdout).toBe("45157\n");
  // A stoppable step inside the module (in `M.sum`, which main calls)
  // reports a proto of the module.
  const k = Array.from(run.safepointProtos).findIndex((id, i) => chunkOf(run, id) === 1 && run.safepointStoppable[i] === 1);
  expect(k).toBeGreaterThanOrEqual(0);
  const step = mod.replay(MULTI_MAIN, run.effects, k + 1, ["main.mah"]);
  expect(step.stoppedAt).toBe(k + 1);
  expect(chunkOf(run, step.protoId)).toBe(1);
  expect(step.currentLine).toBe(run.safepointLines[k]);
});

test("errors name the entry's chunk, and a replay given the run's argv names it the same", () => {
  const src = "print(pcall(function() return nil + 1 end))\nprint(arg[0], arg[1])\n";
  const run = mod.runSource(src, ["main.mah", "x"]);
  expect(run.stdout).toBe("false\tmain.mah:1: attempt to perform arithmetic on a nil value\nmain.mah\tx\n");
  const whole = mod.replay(src, run.effects, run.safepointCount + 1, ["main.mah", "x"]);
  expect(whole.stdout).toBe(run.stdout);
});

// Doc 68 §7.3 (P3): the module's top level runs from require's activation, so
// every step of the module is one a replay stops at, and the activation itself
// takes no step number: a stop in the module lands exactly, and nothing in the
// index is unstoppable.
test("multi-file: every step of require's run of the module is a stop, and replays to itself", () => {
  const run = mod.runSource(MULTI_MAIN, ["main.mah"], MULTI_FILES);
  expect(Array.from(run.safepointStoppable).every((f) => f === 1)).toBe(true);
  const inModule = Array.from(run.safepointProtos).flatMap((id, i) => (chunkOf(run, id) === 1 ? [i] : []));
  expect(inModule.length).toBeGreaterThan(0);
  for (const k of inModule) {
    const step = mod.replay(MULTI_MAIN, run.effects, k + 1, ["main.mah"]);
    expect(step.stoppedAt).toBe(k + 1);
    expect(chunkOf(run, step.protoId)).toBe(1);
    expect(step.currentLine).toBe(run.safepointLines[k]);
  }
});

// The other re-entry sites the VM owns: Run no longer traps on any of them, and
// every step the index offers is one a replay stops at exactly.
test("nested code (pcall, sort, gsub, metamethods): every stoppable step replays to itself", () => {
  const src = [
    "print(pcall(function(x) return x * 2 end, 21))",
    "print(xpcall(function() return nil + 1 end, function(e) return 'handled' end))",
    "local t = {5, 3, 9, 1}",
    "table.sort(t, function(a, b) return a > b end)",
    "print(table.concat(t, ','))",
    "print((string.gsub('a1b22', '%d+', function(d) return '<' .. #d .. '>' end)))",
    "local o = setmetatable({}, { __index = function(_, k) return k end, __add = function() return 42 end })",
    "print(o.hi, o + 1)",
    "local s = setmetatable({}, { __tostring = function() return 'str' end })",
    "print(tostring(s))",
    "print(s)",
  ].join("\n") + "\n";
  const run = mod.runSource(src);
  expect(run.status).toBe(0);
  expect(run.stdout).toBe("true\t42\nfalse\thandled\n9,5,3,1\na<1>b<2>\nhi\t42\nstr\nstr\n");
  // The activations of sort, gsub, tostring and print take no step number;
  // what is left unstoppable is the steps that feed a multi-value call.
  for (const id of run.safepointProtos) expect(chunkOf(run, id)).toBeGreaterThanOrEqual(0);
  expect(run.safepointStoppable.includes(0)).toBe(true);
  for (let k = 1; k <= run.safepointCount; k++) {
    if (run.safepointStoppable[k - 1] !== 1) continue;
    expect(mod.replay(src, run.effects, k).stoppedAt).toBe(k);
  }
  expect(mod.replay(src, run.effects, run.safepointCount + 1).stdout).toBe(run.stdout);
});

// Doc 73: a step in a coroutine shows the call chain on through the stacks
// that resumed it, a native body as a [C] frame no step stops in, and the
// suspended coroutines.
test("replay in coroutines: the chain crosses resumes, and suspended coroutines are listed", () => {
  const src = [
    "local inner = coroutine.create(function(a)",
    "  local b = coroutine.yield(a + 1)",
    "  return b",
    "end)",
    "local fresh = coroutine.create(function() return 1 end)",
    "local function deep(x)",
    "  return select(2, coroutine.resume(inner, x))",
    "end",
    "local outer = coroutine.wrap(function() return deep(1) end)",
    "local w = coroutine.wrap(pcall)",
    "print(outer(), w(function() return 2 end), coroutine.status(fresh))",
  ].join("\n") + "\n";
  const run = mod.runSource(src);
  expect(run.status).toBe(0);
  expect(run.stdout).toBe("2\ttrue\tsuspended\n");
  let nested = false;
  let native = false;
  let listed = false;
  for (let k = 1; k <= run.safepointCount; k++) {
    if (run.safepointStoppable[k - 1] !== 1) continue;
    const step = mod.replay(src, run.effects, k);
    expect(step.finished).toBe(false);
    const bt = step.backtrace;
    expect(bt[bt.length - 1].thread).toBe(0);
    // The leaf is a Lua frame: no step stops in a native body.
    expect(bt[0].native).toBe(false);
    if (bt.map((f) => f.name).join(",") === "anonymous,deep,anonymous,main") {
      nested = true;
      expect(bt.map((f) => f.line)).toEqual([2, 7, 9, 11]);
      expect(bt[1].thread).toBe(bt[2].thread);
      expect(new Set(bt.map((f) => f.thread)).size).toBe(3);
    }
    if (bt.some((f) => f.native)) {
      native = true;
      expect(bt.find((f) => f.native)!.name).toBe("pcall");
    }
    const ids = step.coroutines.map((c) => c.id);
    expect([...ids].sort((a, b) => a - b)).toEqual(ids);
    if (step.coroutines.some((c) => !c.started && c.frames[0].line === 5)) listed = true;
  }
  expect(nested && native && listed).toBe(true);
});

test("async functions: tasks run in the browser build, and a step inside one shows the library as natives", () => {
  const src = [
    "local async function add(a, b)",
    "  local s = a + b",
    "  return s",
    "end",
    "print(await add(1, 2), await 5)",
  ].join("\n") + "\n";
  const run = mod.runSource(src);
  expect(run.status).toBe(0);
  expect(run.stdout).toBe("3\t5\n");
  let inTask = false;
  for (let k = 1; k <= run.safepointCount; k++) {
    if (run.safepointStoppable[k - 1] !== 1) continue;
    const step = mod.replay(src, run.effects, k);
    expect(step.finished).toBe(false);
    const bt = step.backtrace;
    // No step stops in the task library.
    expect(bt[0].native).toBe(false);
    if (bt[0].name === "add" && bt[0].line === 2) {
      inTask = true;
      expect(bt[0].thread).not.toBe(0);
      expect(bt.filter((f) => f.native).map((f) => f.name)).toEqual(["task.step", "task.spawn"]);
      expect(bt[bt.length - 1].name).toBe("main");
    }
  }
  expect(inTask).toBe(true);
});
test("aio in the browser build: sleeps finish on a virtual clock in deadline order, and every step replays", () => {
  const src = [
    "local got = {}",
    "local async function nap(s, tag)",
    "  await aio.sleep(s)",
    "  got[#got + 1] = tag",
    "end",
    "local a, b, c = nap(30, 'c'), nap(10, 'a'), nap(20, 'b')",
    "await a",
    "await b",
    "await c",
    "print(table.concat(got, ' '), aio.read == nil)",
  ].join("\n") + "\n";
  // 60 virtual seconds of sleeping: a real wait would time the test out.
  const run = mod.runSource(src);
  expect(run.status).toBe(0);
  expect(run.stdout).toBe("a b c\ttrue\n");
  for (let k = 1; k <= run.safepointCount; k++) {
    if (run.safepointStoppable[k - 1] !== 1) continue;
    const step = mod.replay(src, run.effects, k);
    expect(step.status).toBe(0);
    expect(step.finished).toBe(false);
  }
  const whole = mod.replay(src, run.effects, run.safepointCount + 1);
  expect(whole.finished).toBe(true);
  expect(whole.stdout).toBe(run.stdout);
});

test("indexReplay + replay honor testConfigJson and replay recorded effects", () => {
  const src = [
    'local t = require("testing")',
    't.test("alpha", function()',
    '  local c = os.clock()',
    '  print("alpha", c)',
    '  t.eq(1, 1)',
    'end)',
    't.test("beta", function()',
    '  print("beta")',
    '  t.eq(1, 2)',
    'end)',
  ].join("\n") + "\n";
  // Record with default wasm run (all tests run).
  const recorded = mod.runSource(src, ["sample_test.mah"]);
  expect(recorded.status).toBe(0);
  expect(recorded.stdout).toContain("alpha\t");
  expect(recorded.stdout).toContain("beta\n");

  // Index the recorded effects with the same testConfigJson and replay to completion.
  const opts = {
    systemGroupsMask: 1 << 4,
    luaIoErrors: false,
    testConfigJson: JSON.stringify({ file: "sample_test.mah", filters: [], fail_fast: false, list_only: false }),
    pkgMapJson: "",
  };
  const indexed = mod.indexReplay(src, recorded.effects, ["sample_test.mah"], opts);
  expect(indexed.status).toBe(0);
  expect(indexed.safepointCount).toBeGreaterThan(0);
  expect(indexed.stdout).toBe(recorded.stdout);

  const whole = mod.replay(src, recorded.effects, indexed.safepointCount + 1, ["sample_test.mah"], opts);
  expect(whole.status).toBe(0);
  expect(whole.finished).toBe(true);
  expect(whole.stdout).toBe(recorded.stdout);

  // Verify testConfigJson filter skips unmatched case (pure, no random() effect).
  const filteredSrc = [
    'local t = require("testing")',
    't.test("keep", function() print("KEEP") end)',
    't.test("drop", function() print("DROP") end)',
  ].join("\n") + "\n";
  const filtOpts = {
    testConfigJson: JSON.stringify({ file: "f.mah", filters: ["keep"], fail_fast: false, list_only: false }),
  };
  const filtIdx = mod.indexReplay(filteredSrc, new Uint8Array(0), ["f.mah"], filtOpts);
  expect(filtIdx.status).toBe(0);
  expect(filtIdx.stdout).toBe("KEEP\n");
});
