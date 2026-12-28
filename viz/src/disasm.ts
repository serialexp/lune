// Pure rendering of a decoded trace into a structural view-model + text form.
//
// This mirrors `src/trace.zig`'s `writeIrInstr` / `writeTrace` so the web view
// matches `mahina --dump-traces`. It is DOM-free and side-effect-free, so the
// cross-language decode test can assert on it directly.

import type { TraceFileOutput, TraceOutput, ConstValueOutput } from "./gen/generated";
import {
  irOpName,
  obsTypeName,
  NO_OPERAND_OPS,
  UNARY_OR_GUARD_OPS,
  TERNARY_AUX_OPS,
  TERMINAL_KIND_NAMES,
} from "./enums";

/** The decoded `ConstValue.body` `{ type, value }` envelope, straight from the
 * generated decoder — a discriminated union keyed on `type`. */
type ConstBody = ConstValueOutput["body"];

export interface InstrRow {
  /** Zero-padded SSA index, e.g. "007". */
  index: string;
  op: string;
  operands: string;
  /** Result/guard type name; omitted (empty) when `unknown`. */
  ty: string;
  /** One-based exit snapshot index (zero when there is no own record). */
  snap: number;
  /** Restore location when the exit has an own record. */
  resume: SnapshotResume | null;
  /** The guest bytecode whose recording emitted this instruction (wire v6
   *  `ord` → `src_by_ord`), or null for the entry prologue, the φ block and
   *  terminal, and traces recorded without the map. */
  src: SourcePoint | null;
}

/** A guest bytecode position: a proto's stable id and an index into its code. */
export interface SourcePoint {
  protoId: number;
  pc: number;
}

export interface SnapshotResume extends SourcePoint {
  pops: number;
  pushes: number;
  survivorBase: number;
  leafBase: number;
}

export interface ConstRow {
  /** Pool index, e.g. "k0". */
  slot: string;
  /** Variant name (int/float/boolean/nil/string). */
  kind: string;
  /** Display value. */
  text: string;
}

/** Bit 30 of an anchor pc: a side trace that starts inside inlined frames
 *  (doc 89 §6.19); the rest is a per-VM index. Mirrors `trace_code.FRAMED_PC_BIT`. */
const FRAMED_PC_BIT = 1 << 30;

export interface TraceView {
  /** Stable `Trace.id` (wire v5) — the key exec logs join on; not a cache position. */
  id: number;
  anchorProtoId: number;
  anchorPc: number;
  /** Where the trace starts: the anchor, or for a trace that starts inside
   *  inlined frames (wire v11 `entry_frames`) the innermost one's bytecode. */
  start: SourcePoint;
  /** How many inlined frames are open where the trace starts. */
  startDepth: number;
  /** Non-zero when the trace starts with a type-stabilizing peeled iteration. */
  peeled: number;
  /** `entry=[r0 r4 …]` slot list. */
  entrySlots: number[];
  instrs: InstrRow[];
  consts: ConstRow[];
}

/** Sentinel `phi.aux` for an internal (slot-less) φ — mirrors `trace.PHI_INTERNAL`. */
const PHI_INTERNAL = -1;

/** Render one instruction's operand column, exactly as `writeIrInstr` does. */
function operandsOf(opName: string, a: number, b: number, aux: number): string {
  if (opName === "slot_load") return `r${aux}`;
  // Doc 43 P5: uref prints its seed slot like slot_load (`writeIrInstr` parity).
  if (opName === "uref") return `r${aux}`;
  // Doc 44: terminal prints its kind tag + resume pc (`writeIrInstr` parity).
  if (opName === "terminal") return `${TERMINAL_KIND_NAMES[a] ?? `kind:${a}`} @ ${aux}`;
  if (opName === "konst") return `k${aux}`;
  // Doc 63: `writeIrInstr` parity — the host site ops carry a site index in a.
  if (opName === "guard_native") return `%${a}  k${aux}`;
  if (opName === "call_host") return `site=${a}`;
  if (opName === "guard_host_epoch") return `site=${a}  A=${aux}`;
  if (opName === "host_result") return `site=${a}  [${aux}]`;
  // φ: slot-bound prints `update=%b -> r{slot}`; internal prints
  // `init=%a update=%b -> internal` (the loop-carried writeback rides the stream).
  if (opName === "phi") {
    return aux === PHI_INTERNAL
      ? `init=%${a} update=%${b} -> internal`
      : `update=%${b} -> r${aux}`;
  }
  if (NO_OPERAND_OPS.has(opName as never)) return "";
  if (UNARY_OR_GUARD_OPS.has(opName as never)) return `%${a}`;
  // ssub/scp: the third operand rides aux as a ref (doc 24 codex #4 / doc 26).
  if (TERNARY_AUX_OPS.has(opName as never)) return `%${a}  %${b}  %${aux}`;
  return `%${a}  %${b}`;
}

/** One piece of a rendered operand column: plain text, or an SSA reference
 *  (`%N`) the IR view links to the row that defines it. */
export type OperandToken = { text: string } | { ref: number };

/** Split an operand column (`operandsOf`'s text) into text and `%N` refs, in
 *  order. Pure. */
export function operandTokens(operands: string): OperandToken[] {
  const out: OperandToken[] = [];
  const re = /%(\d+)/g;
  let last = 0;
  for (let m = re.exec(operands); m !== null; m = re.exec(operands)) {
    if (m.index > last) out.push({ text: operands.slice(last, m.index) });
    out.push({ ref: Number(m[1]) });
    last = m.index + m[0].length;
  }
  if (last < operands.length) out.push({ text: operands.slice(last) });
  return out;
}

/** Decode a byte-string const to a printable form (ASCII as-is, else `\xNN`). */
export function bytesToDisplay(bytes: number[]): string {
  let out = "";
  for (const c of bytes) {
    if (c >= 0x20 && c < 0x7f && c !== 0x5c) out += String.fromCharCode(c);
    else if (c === 0x5c) out += "\\\\";
    else out += "\\x" + c.toString(16).padStart(2, "0");
  }
  return out;
}

function constToRow(index: number, body: ConstBody): ConstRow {
  const slot = `k${index}`;
  switch (body.type) {
    case "ConstNil":
      return { slot, kind: "nil", text: "nil" };
    case "ConstBool":
      return { slot, kind: "boolean", text: body.value.v !== 0 ? "true" : "false" };
    case "ConstInt":
      return { slot, kind: "int", text: body.value.v.toString() };
    case "ConstFloat":
      return { slot, kind: "float", text: floatToDisplay(body.value.v) };
    case "ConstString":
      return { slot, kind: "string", text: `"${bytesToDisplay(body.value.v)}"` };
  }
}

export function floatToDisplay(v: number): string {
  if (Number.isNaN(v)) return "nan";
  if (v === Infinity) return "inf";
  if (v === -Infinity) return "-inf";
  // Preserve -0.0 visibly.
  if (v === 0 && 1 / v === -Infinity) return "-0";
  return String(v);
}

/** Resolve the leaf of a record, not the source of the guard that names it.
 *  For glue, offsets are relative to the terminal common ancestor. */
function snapshotResume(
  t: TraceOutput,
  record: TraceOutput["exit_snapshots"][number],
  survivorBases: number[],
): SnapshotResume | null {
  const { pops, frames_len: pushes } = record;
  const survivorBase = survivorBases[pops];
  if (survivorBase === undefined) return null;
  const leaf = pushes === 0 ? undefined : t.exit_frames[record.frames_begin + pushes - 1];
  if (pushes !== 0 && !leaf) return null;
  const parent = t.glue_pops[pops - 1];
  return {
    protoId: leaf?.proto_id ?? parent?.parent_proto_id ?? t.anchor_proto_id,
    pc: record.resume_pc,
    pops,
    pushes,
    survivorBase,
    leafBase: leaf?.base_off ?? survivorBase,
  };
}

/** Build the structural view-model for a single decoded trace. */
export function traceToView(t: TraceOutput): TraceView {
  const leaf = t.entry_frames.at(-1);
  // B for each possible executed prefix: sum of the remaining shifts.
  const survivorBases = new Array<number>(t.glue_pops.length + 1);
  survivorBases[t.glue_pops.length] = 0;
  for (let i = t.glue_pops.length - 1; i >= 0; i--) {
    survivorBases[i] = survivorBases[i + 1] + t.glue_pops[i].shift;
  }
  const resumes = t.exit_snapshots.map((record) => snapshotResume(t, record, survivorBases));
  const instrs: InstrRow[] = t.instrs.map((ins, i) => {
    const op = irOpName(ins.op);
    const tyName = obsTypeName(ins.ty);
    const sp = ins.ord > 0 ? t.src_by_ord[ins.ord] : undefined;
    return {
      index: i.toString().padStart(3, "0"),
      op,
      operands: operandsOf(op, ins.a, ins.b, ins.aux),
      ty: tyName === "unknown" ? "" : tyName,
      snap: ins.snap,
      resume: resumes[ins.snap - 1] ?? null,
      src: sp ? { protoId: sp.proto_id, pc: sp.pc } : null,
    };
  });

  const consts: ConstRow[] = t.consts.map((c, i) => constToRow(i, c.body));

  return {
    id: t.id,
    anchorProtoId: t.anchor_proto_id,
    anchorPc: t.anchor_pc,
    start: leaf ? { protoId: leaf.proto_id, pc: t.entry_pc } : { protoId: t.anchor_proto_id, pc: t.anchor_pc },
    startDepth: t.entry_frames.length,
    peeled: t.peeled,
    entrySlots: t.entry_slots,
    instrs,
    consts,
  };
}

export function viewsOf(file: TraceFileOutput): TraceView[] {
  return file.traces.map(traceToView);
}

/**
 * Reproduce `mahina --dump-traces` body text for one trace (header uses the proto
 * *id*, since the artifact has no proto name). Columns match `writeTrace`:
 * `  %NNN  <op padded to 13><operands>`. Loop-carried writebacks now ride the
 * instruction stream as slot-bound `phi` rows (no separate `exit:` line).
 */
export function traceToText(t: TraceOutput): string {
  const v = traceToView(t);
  const lines: string[] = [];
  const anchor = v.startDepth > 0 ? `framed#${v.anchorPc & ~FRAMED_PC_BIT} at ${v.start.protoId}:${v.start.pc}` : v.anchorPc;
  lines.push(`trace ${v.anchorProtoId}:${anchor}  entry=[${v.entrySlots.map((s) => `r${s}`).join(" ")}]`);
  for (const row of v.instrs) {
    lines.push(`  %${row.index}  ${row.op.padEnd(13)}${row.operands}`);
  }
  return lines.join("\n") + "\n";
}
