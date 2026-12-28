// Dual-execution differential validator (Phase 7 v3, Commit 3).
//
// The same source runs through two *different engines* — the in-browser wasm VM
// and the native binary (via the dev-server `POST /run` middleware) — and this
// module compares their artifacts byte-for-byte. Two independent engines
// agreeing is a far stronger determinism guarantee than two native runs
// agreeing (docs/design/02-determinism.md).
//
// Scope of the byte-identity claim:
//   - A fully deterministic program (zero recorded effects) MUST produce
//     byte-identical keyframe + effects + trace + stdout across both engines. Any
//     mismatch there is flagged for inspection (`ok = false`). Note that basic
//     IEEE-754 float ops (+, -, *, /) ARE bit-identical across wasm and x86-64,
//     so ordinary float programs pass; only transcendentals / NaN payloads can
//     diverge (02-determinism.md's deferred cross-platform-FP item) and would
//     surface here as a flagged divergence — the documented carve-out, to be
//     read by a human, not silently hidden.
//   - clock() and friends are recorded nondeterministic *inputs*: the two engines
//     see independent values, so their effect logs (and any heap state derived
//     from them) differ BY DESIGN. That is expected, labelled, and does not fail
//     the verdict. Such a program's determinism is verified by *replay*, not by
//     this cross-engine record-vs-record comparison.
//   - A program that needs a system interface the browser lacks (files, stdin,
//     the environment, the wall clock — docs/design/65-cli-host-library.md Q10)
//     is not compared at all. Both engines run with the playground's groups, so
//     such a program stops at the same missing function in both; the VM's
//     error says which interface it needed, and the report is a refusal that
//     names it rather than a vacuous match.
//
// Effect counts are read decode-free (a plain u32 prefix). The keyframe, however,
// is normalized through the snapshot decoder before comparison to neutralize the
// one host-injected difference: the native CLI populates `arg[0]` = the script
// path (a nondeterministic temp path, commit 94cf36e), while the wasm embedding
// has no argv and leaves it unset. That is an *embedding* difference, not a
// language-determinism one, so `keyframeSansArg` drops integer key `0` from the
// global `arg` table on both sides. Every OTHER part of the reachable state is
// preserved with full fidelity — i64 globals as exact decimals, float64s by raw
// bits, and the `loaded_chunks` list — so a genuine cross-engine divergence still
// surfaces. (The trace/effects artifacts stay byte-compared.)

import { SnapshotFileDecoder } from "./gen/generated";

const td = new TextDecoder();

/** True when a decoded SnapValue is a heap reference. */
function svId(sv: any): number | null {
  return sv && sv.tag === 4 ? Number(sv.body.value.id) : null;
}

// Lossless JSON scalarization: a bigint is emitted as its exact decimal string (a
// `Number` cast would silently collapse any i64/u64 above 2^53), and raw bytes as
// a numeric array.
const jsonReplacer = (_k: string, v: any) =>
  typeof v === "bigint" ? `i64:${v.toString()}` : v instanceof Uint8Array ? Array.from(v) : v;

// A float64's exact 8-byte little-endian bit pattern as hex. Comparing the bits
// (not the JS `number`) preserves the divergences JSON.stringify would erase: NaN
// payloads, ±Infinity (both → `null`), and −0 (→ `0`).
function f64Bits(v: number): string {
  const dv = new DataView(new ArrayBuffer(8));
  dv.setFloat64(0, v, true);
  return dv.getBigUint64(0, true).toString(16).padStart(16, "0");
}

/**
 * Decode a keyframe, drop `arg[0]`, and return a canonical structural string in
 * which every object is relabelled by its first-visit order in a deterministic
 * walk from the roots (globals → string metatable → stack → frames → open
 * upvalues, each object's edges in a fixed order). Absolute object ids are never
 * emitted — only these traversal-relative indices — so the id SHIFT that native
 * introduces by allocating `arg[0]` = script path mid-sequence (which bumps every
 * later object's id by one vs the wasm embedding, and interns extra global-name
 * strings) cancels out. Scalars keep full fidelity: i64 as an exact decimal,
 * float64 by raw bits (NaN/±Inf/−0 distinguished), and `loaded_chunks` is emitted
 * in load order — so the ONLY thing this normalization hides is the host-injected
 * `arg[0]`; any real divergence elsewhere still yields a different string. Returns
 * a distinct fallback string if the buffer can't be decoded, so a malformed
 * keyframe surfaces as a mismatch rather than throwing.
 */
export function keyframeSansArg(bytes: Uint8Array): string {
  let kf: any;
  try {
    kf = new SnapshotFileDecoder(bytes).decode().keyframe;
  } catch {
    return `undecodable:${bytes.length}`;
  }
  const byId = new Map<number, any>();
  for (const o of kf.objects) byId.set(Number(o.id), o);
  const displayNumbers = new Map<number, string>();
  for (const entry of kf.display_numbers) displayNumbers.set(entry.object_id, entry.number.toString());

  // Neutralize the single host-injected slot globals["arg"][0]. The native CLI
  // sets arg[0] = the script path (a nondeterministic temp path); the wasm
  // embedding may leave it unset. We drop integer key 0 from `arg` on BOTH sides —
  // symmetric, so a user-set arg[0] cancels too — and leave every other slot
  // (arg[1..], arg.foo) intact, so a genuine divergence there still surfaces.
  // Tables now keep a contiguous key run starting at 0 in the array part, but an
  // older/sparse shape may keep key 0 in the hash part; normalize both forms. The
  // now-orphaned path string simply isn't reached by the traversal below and drops
  // out on its own.
  const globals = byId.get(Number(kf.globals_id));
  if (globals && globals.obj_type === 1) {
    for (const e of globals.body.value.entries) {
      const keyId = svId(e.key);
      if (keyId === null) continue;
      const keyObj = byId.get(keyId);
      if (keyObj && keyObj.obj_type === 0 && td.decode(new Uint8Array(keyObj.body.value.bytes)) === "arg") {
        const argId = svId(e.val);
        const argTable = argId !== null ? byId.get(argId) : null;
        if (argTable && argTable.obj_type === 1) {
          const body = argTable.body.value;
          if (body.array.length > 0) body.array = body.array.slice(1);
          body.entries = body.entries.filter(
            (ae: any) => !(ae.key.tag === 2 && ae.key.body.value.v === 0n),
          );
        }
      }
    }
  }

  // Assign each reachable object a canonical index in BFS-from-roots order. `visit`
  // returns the (stable) index, enqueueing the object the first time it's seen; a
  // strict FIFO walk means dequeue order == index order, so the emitted list lines
  // up with the indices the edges reference.
  const canon = new Map<number, number>();
  const queue: number[] = [];
  const visit = (id: number | null): number | null => {
    if (id === null || !byId.has(id)) return null;
    const existing = canon.get(id);
    if (existing !== undefined) return existing;
    const idx = canon.size;
    canon.set(id, idx);
    queue.push(id);
    return idx;
  };
  // A SnapValue → canonical form. Heap ref → traversal index; int64 → exact decimal
  // (lossless past 2^53); float64 → raw bits (NaN/±Inf/−0 distinguished); nil/bool
  // pass through their scalar body.
  const canonSv = (sv: any): any => {
    switch (sv.tag) {
      case 4:
        return { ref: visit(Number(sv.body.value.id)) };
      case 2:
        return { i64: sv.body.value.v.toString() };
      case 3:
        return { f64: f64Bits(sv.body.value.v) };
      default:
        return { tag: sv.tag, body: sv.body };
    }
  };

  const canonFrame = (fr: any) => ({ closure: visit(Number(fr.closure_id)), pc: fr.pc, base: fr.base, ret_dest: fr.ret_dest, ret_count: fr.ret_count });
  const canonOpen = (uv: any) => ({ stack_index: uv.stack_index, upvalue: visit(Number(uv.upvalue_id)) });
  // A stack that isn't running (doc 73): laid out as the running one is.
  const canonContext = (c: any) => ({ stack: c.stack.map(canonSv), frames: c.frames.map(canonFrame), open_upvalues: c.open_upvalues.map(canonOpen) });

  const roots = {
    globals: visit(Number(kf.globals_id)),
    string_metatable: Number(kf.string_metatable_id) > 0 ? visit(Number(kf.string_metatable_id) - 1) : -1,
    // The io library's roots (doc 65): the file metatable, the default files
    // and the handle-id counter, all deterministic.
    file_metatable: Number(kf.file_metatable_id) > 0 ? visit(Number(kf.file_metatable_id) - 1) : -1,
    rng_metatable: Number(kf.rng_metatable_id) > 0 ? visit(Number(kf.rng_metatable_id) - 1) : -1,
    bytes_metatable: Number(kf.bytes_metatable_id) > 0 ? visit(Number(kf.bytes_metatable_id) - 1) : -1,
    sha256_metatable: Number(kf.sha256_metatable_id) > 0 ? visit(Number(kf.sha256_metatable_id) - 1) : -1,
    io_input: Number(kf.io_input_id) > 0 ? visit(Number(kf.io_input_id) - 1) : -1,
    io_output: Number(kf.io_output_id) > 0 ? visit(Number(kf.io_output_id) - 1) : -1,
    next_file_id: kf.next_file_id,
    next_display_number: kf.next_display_number.toString(),
    stack: kf.stack.map(canonSv),
    frames: kf.frames.map(canonFrame),
    open_upvalues: kf.open_upvalues.map(canonOpen),
    // Doc 73: the coroutine running the stack above, and the main stack
    // while it does.
    current: Number(kf.current_id) > 0 ? visit(Number(kf.current_id) - 1) : -1,
    main_context: kf.main_context.map(canonContext),
    // Doc 86 §6.1: the VM state outside the heap (the PRNG, the step and
    // effect counters, the cursor, the pins and the installed groups).
    vm_state: kf.vm_state,
    // Doc 86 §6.1: what an embedding host holds, its objects relabelled as
    // every other root's are.
    host_roots: {
      refs: kf.host_roots.refs.map((r: any) => ({ value: canonSv(r.value), generation: r.generation })),
      free: kf.host_roots.free,
      parked: kf.host_roots.parked.map(canonSv),
    },
    // Doc 86 §9.6 (v28): the host entry the run was inside, if any. Its
    // fields are stack positions and counters, already canonical.
    host_entry: kf.host_entry.map((e: any) => ({ entry_top: e.entry_top, base: e.base, want: e.want.toString(), begin: e.begin.toString() })),
  };

  const objects: any[] = [];
  for (let i = 0; i < queue.length; i++) {
    const o = byId.get(queue[i]);
    if (!o) continue;
    let body: any;
    switch (o.obj_type) {
      case 0: // string
        body = { str: Array.from(new Uint8Array(o.body.value.bytes)) };
        break;
      case 1: { // table
        const t = o.body.value;
        body = {
          array: t.array.map(canonSv),
          entries: t.entries.map((e: any) => ({ key: canonSv(e.key), val: canonSv(e.val) })),
          metatable: Number(t.metatable_id) > 0 ? visit(Number(t.metatable_id) - 1) : -1,
          // The physical array part (doc 61 Phase K): lane, commitment and a
          // live grid are state, since they decide later inflation. So is the
          // rehash trigger, which decides where later integer keys land.
          lane: t.lane,
          flags: t.flags,
          rehash_threshold: String(t.rehash_threshold),
          grid: t.grid.map((g: any) => ({
            elem: g.elem,
            stride: g.stride,
            row_len: Array.from(g.row_len),
            cells: g.cells.map(canonSv),
          })),
        };
        break;
      }
      case 2: // closure
        body = { proto_id: o.body.value.proto_id, upvalues: o.body.value.upvalue_ids.map((u: any) => visit(Number(u))) };
        break;
      case 3: // native, and the values bound to it (a coroutine.wrap function's coroutine)
        body = { name: Array.from(new Uint8Array(o.body.value.name)), bound: o.body.value.bound.map(canonSv) };
        break;
      case 4: // upvalue
        body = { closed: o.body.value.closed, value: canonSv(o.body.value.value) };
        break;
      case 7: { // file handle; the fingerprint is host metadata, not program state
        const f = o.body.value;
        body = { file_id: f.file_id, kind: f.kind, mode: f.mode, closed: f.closed, path: Array.from(new Uint8Array(f.path)) };
        break;
      }
      case 8: { // coroutine (doc 73): its wiring and, when it isn't running, its stack
        const t = o.body.value;
        body = {
          kind: t.kind,
          status: t.status,
          body: canonSv(t.body),
          resumer: Number(t.resumer_id) > 0 ? visit(Number(t.resumer_id) - 1) : -1,
          death: t.death.map(canonSv),
          ret: [t.ret_lo, t.ret_c, t.wrapped],
          yield: [t.yield_lo, t.yield_c],
          has_stack: t.has_stack,
          context: t.context.map(canonContext),
        };
        break;
      }
      case 11: { // seeded PRNG userdata (doc 93 §7.2)
        const r = o.body.value;
        body = { rng: [r.s0.toString(), r.s1.toString(), r.s2.toString(), r.s3.toString()] };
        break;
      }
      case 12: // compact bytes buffer (doc 94)
        body = { bytes: Array.from(new Uint8Array(o.body.value.bytes)) };
        break;
      case 13: // streaming SHA-256 hasher (doc 94)
        body = {
          s: Array.from(o.body.value.s),
          buf: Array.from(new Uint8Array(o.body.value.buf)),
          total_len: String(o.body.value.total_len),
        };
        break;
      default:
        body = { unknown: o.obj_type };
    }
    objects.push({ obj_type: o.obj_type, display_number: displayNumbers.get(o.id), body });
  }

  // Runtime-`load`ed chunks are order-significant metadata with no object ids to
  // relabel — emit them verbatim (in load order) so differing loaded source/name
  // is not masked (finding: keyframeSansArg previously omitted them entirely).
  const loaded_chunks = kf.loaded_chunks.map((c: any) => ({
    source: Array.from(new Uint8Array(c.source)),
    name: Array.from(new Uint8Array(c.name)),
    owner: c.owner,
  }));

  const pkg_map = {
    has_project_root: kf.pkg_map.has_project_root,
    owners: kf.pkg_map.owners.map((o: any) => ({
      kind: o.kind,
      key_prefix: Array.from(new Uint8Array(o.key_prefix)),
      shown_prefix: Array.from(new Uint8Array(o.shown_prefix)),
      deps: o.deps.map((d: any) => ({
        key: Array.from(new Uint8Array(d.key)),
        owner: d.owner,
      })),
    })),
  };

  const pkg_resolved = kf.pkg_resolved.map((e: any) => ({
    owner: e.owner,
    name: Array.from(new Uint8Array(e.name)),
    key: Array.from(new Uint8Array(e.key)),
  }));

  return JSON.stringify({ roots, objects, loaded_chunks, pkg_map, pkg_resolved }, jsonReplacer);
}

/** The tail of the VM's error for a member of a system group the VM lacks
 *  (`Vm.missing_system_phrase`, src/interp.zig). Keep the two in step. */
export const MISSING_SYSTEM_PHRASE = "system interface, which this VM does not have";

/** Doc 65 Q10: the clause naming the system interface a run stopped for
 *  ("io.open needs the 'files' system interface"), or null when it did not.
 *  Only an uncaught error counts: a program that handles the miss itself
 *  (`pcall`) ran the same in both engines and is compared as usual. */
export function missingSystemInterface(diagnostics: string): string | null {
  const at = diagnostics.indexOf(MISSING_SYSTEM_PHRASE);
  if (at < 0) return null;
  const start = diagnostics.lastIndexOf("; ", at);
  return diagnostics.slice(start < 0 ? 0 : start + 2, at + "system interface".length);
}

/** One engine's run output (wasm or native), artifacts as raw bytes. */
export interface RunArtifacts {
  status: number;
  stdout: string;
  /** The run's error text (empty when it finished). */
  diagnostics: string;
  keyframe: Uint8Array;
  effects: Uint8Array;
  trace: Uint8Array;
}

export type ArtifactName = "keyframe" | "effects" | "trace";

export interface ArtifactDiff {
  name: ArtifactName;
  match: boolean;
  wasmLen: number;
  nativeLen: number;
  /** First differing byte offset (null when identical). */
  firstDiffByte: number | null;
  /** Set when a mismatch is *expected* (and why); null when match or unexplained. */
  expectedNote: string | null;
}

export interface DiffReport {
  /** True iff every artifact matches OR every mismatch is an explained, expected
   *  divergence — i.e. there is no UNEXPLAINED mismatch. False when refused. */
  ok: boolean;
  /** Set when the program needs a system interface the browser lacks (doc 65
   *  Q10): why it was not compared. Nothing else in the report is then
   *  meaningful (`artifacts` is empty). */
  refused: string | null;
  /** Whether both engines saw zero recorded effects (the strong-claim regime). */
  deterministic: boolean;
  /** Recorded-effect counts (wasm, native) read from each log's u32 prefix. */
  wasmEffects: number;
  nativeEffects: number;
  stdoutMatch: boolean;
  /** Set when a stdout mismatch is expected (nondeterministic input printed). */
  stdoutNote: string | null;
  artifacts: ArtifactDiff[];
}

/** Byte-for-byte comparison; returns the first differing offset, if any. */
function compareBytes(a: Uint8Array, b: Uint8Array): number | null {
  const n = Math.min(a.length, b.length);
  for (let i = 0; i < n; i++) {
    if (a[i] !== b[i]) return i;
  }
  if (a.length !== b.length) return n;
  return null;
}

/** The recorded-effect count, read straight from the EffectFile's u32 length
 *  prefix (layout: `version: u32`, `effects.length: u32`, …). Decode-free, so it
 *  sidesteps the buggy per-effect decoder. Returns −1 for a malformed buffer. */
function effectCount(bytes: Uint8Array): number {
  if (bytes.length < 8) return -1;
  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  return dv.getUint32(4, true);
}

/**
 * Compare a wasm run against a native run of the same source. Pure: no DOM, no
 * I/O — both sides are passed in already-collected.
 */
export function diffRuns(wasm: RunArtifacts, native: RunArtifacts): DiffReport {
  const wasmEffects = effectCount(wasm.effects);
  const nativeEffects = effectCount(native.effects);
  const deterministic = wasmEffects === 0 && nativeEffects === 0;

  const refused = missingSystemInterface(native.diagnostics) ?? missingSystemInterface(wasm.diagnostics);
  if (refused !== null) {
    return { ok: false, refused, deterministic, wasmEffects, nativeEffects, stdoutMatch: wasm.stdout === native.stdout, stdoutNote: null, artifacts: [] };
  }

  const order: ArtifactName[] = ["keyframe", "effects", "trace"];
  const artifacts: ArtifactDiff[] = order.map((name) => {
    const w = wasm[name];
    const n = native[name];
    // The keyframe is compared structurally with the global `arg` table excluded
    // (see the module header): native's `arg[0]` = script path never byte-matches
    // wasm's empty arg, but that's an embedding difference, not a determinism one.
    // effects/trace stay byte-exact.
    let firstDiffByte: number | null;
    if (name === "keyframe") {
      firstDiffByte = keyframeSansArg(w) === keyframeSansArg(n) ? null : 0;
    } else {
      firstDiffByte = compareBytes(w, n);
    }
    const match = firstDiffByte === null;

    let expectedNote: string | null = null;
    if (!match && !deterministic) {
      if (name === "effects") {
        expectedNote = `expected: ${wasmEffects}/${nativeEffects} nondeterministic input(s) recorded independently by each engine`;
      } else if (name === "keyframe") {
        expectedNote = "expected: heap state derived from a recorded nondeterministic input";
      }
      // `trace` is control-flow/IR, independent of an effect's *value*, so a
      // trace mismatch is NOT auto-excused even in the nondeterministic regime.
    }

    return { name, match, wasmLen: w.length, nativeLen: n.length, firstDiffByte, expectedNote };
  });

  // stdout may legitimately differ when the program prints a nondeterministic
  // input; otherwise a mismatch is real.
  const stdoutMatch = wasm.stdout === native.stdout;
  let stdoutNote: string | null = null;
  if (!stdoutMatch && !deterministic) {
    stdoutNote = "expected: a nondeterministic input was printed";
  }

  const unexplainedArtifact = artifacts.some((a) => !a.match && a.expectedNote === null);
  const unexplainedStdout = !stdoutMatch && stdoutNote === null;
  const statusMatch = wasm.status === native.status;
  const ok = !unexplainedArtifact && !unexplainedStdout && statusMatch;

  return { ok, refused: null, deterministic, wasmEffects, nativeEffects, stdoutMatch, stdoutNote, artifacts };
}
