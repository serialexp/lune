// The counting-loop fixture is a Zig VM recording migrated from v12 to v13
// through the generated codecs (pops = 0, glue_pops = []). The structure of
// the original recording must survive the wire change.
//
// The fixture is committed (viz/fixtures/counting-loop.mahinatrace); regenerate it
// with:
//   zig build && ./zig-out/bin/mahina --emit-traces \
//       viz/fixtures/counting-loop.mahinatrace viz/fixtures/counting-loop.lua

import { test, expect } from "vitest";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { decodeTraceFile } from "../src/decode";
import { TraceFileEncoder } from "../src/gen/generated";
import { traceToView, traceToText, operandTokens } from "../src/disasm";
import { irOpName } from "../src/enums";

const fixturePath = fileURLToPath(new URL("../fixtures/counting-loop.mahinatrace", import.meta.url));
const bytes = new Uint8Array(readFileSync(fixturePath));

test("decodes the fixture header + trace count", () => {
  const file = decodeTraceFile(bytes);
  expect(file.version).toBe(13); // v13: glue pops
  expect(file.traces.length).toBe(1);
  expect(file.traces[0].id).toBe(0); // the first trace minted in the run
});

test("operand columns split into text and %N references", () => {
  expect(operandTokens("%10  %1")).toEqual([{ ref: 10 }, { text: "  " }, { ref: 1 }]);
  expect(operandTokens("init=%3 update=%12 -> internal")).toEqual([
    { text: "init=" },
    { ref: 3 },
    { text: " update=" },
    { ref: 12 },
    { text: " -> internal" },
  ]);
  expect(operandTokens("r4")).toEqual([{ text: "r4" }]);
  expect(operandTokens("")).toEqual([]);
});

test("a file that isn't a .mahinatrace fails with a reason", () => {
  const withVersion = (v: number, rest: number[]) => {
    const b = new Uint8Array(4 + rest.length);
    new DataView(b.buffer).setUint32(0, v, true);
    b.set(rest, 4);
    return b;
  };
  expect(() => decodeTraceFile(new Uint8Array([5, 0, 0]))).toThrow("only 3 byte(s)");
  // A keyframe (snapshot v28) or any other version word.
  expect(() => decodeTraceFile(withVersion(28, [0, 0, 0, 0]))).toThrow("version word 28, expected 13");
  // The right version word, then a trace count the bytes can't hold.
  expect(() => decodeTraceFile(withVersion(13, [9, 0, 0, 0]))).toThrow("not a .mahinatrace");
  // A whole trace file with something after it.
  const padded = new Uint8Array(bytes.length + 3);
  padded.set(bytes);
  expect(() => decodeTraceFile(padded)).toThrow("3 byte(s) left over");
  // An empty cache is a valid file.
  expect(decodeTraceFile(withVersion(13, [0, 0, 0, 0])).traces).toEqual([]);
});

test("trace anchor + array shapes match the recorded counting loop", () => {
  const file = decodeTraceFile(bytes);
  const t = file.traces[0];

  // Anchor: root proto (id 0), loop header at pc 5.
  expect(t.anchor_proto_id).toBe(0);
  expect(t.anchor_pc).toBe(5);

  // Shape recorded for `for i=1,2000 do n = n + i*2 end` (see --dump-traces).
  // v2: loop-carried writebacks ride the instr stream as slot-bound φ nodes
  // (the separate `exit_stores` list is gone), so the body is longer and the
  // `loop` terminator sits past the φ rows.
  expect(t.instrs.length).toBe(22);
  expect(t.entry_slots).toEqual([2, 3, 1, 0]);

  // The straight-line body terminates in a single `loop` back-edge.
  expect(irOpName(t.instrs[t.instrs.length - 1].op)).toBe("loop");
  // Three carried slots survive the dead-temporary filter, as slot-bound φ rows
  // just before the loop (r0, r1, r4 — the live loop-carried registers).
  // (Recorded with the numeric-for step guards and the preheader, wire v8.)
  const phis = t.instrs.filter((i) => irOpName(i.op) === "phi");
  expect(phis.length).toBe(3);
});

test("the single const is the integer literal 2 (i*2)", () => {
  const file = decodeTraceFile(bytes);
  const consts = file.traces[0].consts;
  expect(consts.length).toBe(1);
  // tag 2 == int (mirrors value.Tag.int); body is the runtime {type,value} envelope.
  expect(consts[0].tag).toBe(2);
  const body = consts[0].body as unknown as { type: string; value: { v: bigint } };
  expect(body.type).toBe("ConstInt");
  expect(body.value.v).toBe(2n);
});

test("disasm view-model renders operands like writeIrInstr", () => {
  const file = decodeTraceFile(bytes);
  const view = traceToView(file.traces[0]);

  expect(view.instrs[0]).toMatchObject({ index: "000", op: "slot_load", operands: "r2" });
  expect(view.instrs[7]).toMatchObject({ op: "konst", operands: "k0" });
  // mul %5 %7  (two operands)
  expect(view.instrs[9]).toMatchObject({ op: "mul", operands: "%5  %7" });
  // a guard renders a single operand
  expect(view.instrs[8]).toMatchObject({ op: "guard_int", operands: "%5" });
  // a slot-bound φ renders its back-edge update and target register
  expect(view.instrs[18]).toMatchObject({ op: "phi", operands: "update=%12 -> r0" });
  // loop terminator has no operands (now past the φ rows)
  expect(view.instrs[21]).toMatchObject({ op: "loop", operands: "" });

  expect(view.consts[0]).toEqual({ slot: "k0", kind: "int", text: "2" });
});

test("traceToText reproduces the dump body (header uses proto id)", () => {
  const file = decodeTraceFile(bytes);
  const text = traceToText(file.traces[0]);
  // Header + first/last instruction lines, byte-for-byte vs --dump-traces
  // (the artifact carries the proto id, so the header shows `0:5` not `main:5`).
  expect(text.startsWith("trace 0:5  entry=[r2 r3 r1 r0]\n")).toBe(true);
  expect(text).toContain("\n  %000  slot_load    r2\n");
  expect(text).toContain("\n  %009  mul          %5  %7\n");
  // v2: loop-carry rides the instr stream as slot-bound φ rows; the `exit:`
  // footer is gone and the `loop` terminator sits past the φ block.
  expect(text).toContain("\n  %018  phi          update=%12 -> r0\n");
  expect(text).toContain("\n  %021  loop         \n");
});

test("instructions carry the bytecode that emitted them (wire v6 source map)", () => {
  const view = traceToView(decodeTraceFile(bytes).traces[0]);
  // The loop body's `mul` came from a bytecode in the root proto.
  const mul = view.instrs[9];
  expect(mul.src).not.toBeNull();
  expect(mul.src!.protoId).toBe(0);
  // The entry prologue, the φ block and the terminal belong to no bytecode.
  expect(view.instrs[0].src).toBeNull();
  expect(view.instrs[18].src).toBeNull();
  expect(view.instrs[21].src).toBeNull();
});

test("a file of the previous wire version is refused", () => {
  const old = bytes.slice();
  new DataView(old.buffer).setUint32(0, 12, true);
  expect(() => decodeTraceFile(old)).toThrow("version word 12, expected 13");
});

test("a trace's inlined frame stacks survive encode and decode (wire v10)", () => {
  const file = decodeTraceFile(bytes);
  const frames = [
    { proto_id: 7, base_off: 10, caller_pc: 4, closure: 2, ret_dest: 3, ret_count: 1, protect: 1, cont: 0, phase: 0 },
    { proto_id: 70000, base_off: 70001, caller_pc: 70002, closure: 65535, ret_dest: 6, ret_count: 8, protect: 0, cont: 1, phase: 1 },
  ];
  const t = file.traces[0];
  t.exit_frames = frames;
  t.exit_snapshots[0].frames_begin = 0;
  t.exit_snapshots[0].frames_len = 2;
  t.exit_snapshots[0].top = 65535;
  const got = decodeTraceFile(new TraceFileEncoder().encode(file)).traces[0];
  expect(got.exit_frames).toEqual(frames);
  expect(got.exit_snapshots).toEqual(t.exit_snapshots);
  // The field after the frames still lines up.
  expect(got.exit_snap_by_ord).toEqual(t.exit_snap_by_ord);
});

test("a trace that starts inside inlined frames is named by its innermost one (wire v11)", () => {
  const file = decodeTraceFile(bytes);
  const t = file.traces[0];
  // In its root's own frame, a trace starts at its anchor.
  expect(t.entry_frames).toEqual([]);
  expect(t.entry_pc).toBe(0);
  const plain = traceToView(t);
  expect(plain.start).toEqual({ protoId: t.anchor_proto_id, pc: t.anchor_pc });
  expect(plain.startDepth).toBe(0);

  const frame = { proto_id: 7, base_off: 10, caller_pc: 4, closure: 0, ret_dest: 3, ret_count: 1, protect: 0, cont: 0, phase: 0 };
  t.anchor_pc = (1 << 30) | 5;
  t.entry_pc = 12;
  t.entry_frames = [frame, { ...frame, proto_id: 9, base_off: 20 }];
  const got = decodeTraceFile(new TraceFileEncoder().encode(file)).traces[0];
  expect(got.entry_frames).toEqual(t.entry_frames);
  const view = traceToView(got);
  expect(view.start).toEqual({ protoId: 9, pc: 12 });
  expect(view.startDepth).toBe(2);
  expect(traceToText(got)).toContain(`trace ${t.anchor_proto_id}:framed#5 at 9:12  entry=[`);
});

test("a trace carries its exit contract (wire v10)", () => {
  const t = decodeTraceFile(bytes).traces[0];
  // The counting loop is a committed trace: its exits restore the sparse
  // records of the one record store, which each exit names by `snap` and
  // each bytecode ordinal by `exit_snap_by_ord`.
  expect(t.deopt_mode).toBe(2);
  // Nothing in a counting loop runs an effect in guest order.
  expect(t.inline_effects).toBe(0);
  expect(t.exit_snapshots.length).toBeGreaterThan(0);
  for (const i of t.instrs) expect(i.snap).toBeLessThanOrEqual(t.exit_snapshots.length);
  expect(t.instrs.some((i) => i.snap !== 0)).toBe(true);
  for (const s of t.exit_snapshots) expect(s.slots_begin + s.slots_len).toBeLessThanOrEqual(t.exit_snapshot_slots.length);
  // The loop inlines no call, so no record names a frame.
  expect(t.exit_frames).toEqual([]);
  expect(t.glue_pops).toEqual([]);
  for (const s of t.exit_snapshots) expect([s.frames_len, s.pops]).toEqual([0, 0]);
  expect(t.exit_snap_by_ord.length).toBe(t.src_by_ord.length);
});

test("wire v13 resolves the leaf and base of glue exits, including a partial pop without a push", () => {
  const file = decodeTraceFile(bytes);
  const t = file.traces[0];
  const pops = [
    { parent_proto_id: 70_001, parent_resume_pc: 4, shift: 6, ret_dest: 2, ret_count: 1 },
    { parent_proto_id: 70_002, parent_resume_pc: 7, shift: 10, ret_dest: 4, ret_count: 3 },
  ];
  t.glue_pops = pops;
  t.exit_snapshot_slots = [{ slot: 28, ref: 3 }, { slot: 12, ref: 4 }];
  t.exit_frames = [{ proto_id: 801, base_off: 26, caller_pc: 8, closure: 2, ret_dest: 3, ret_count: 1, protect: 0, cont: 0, phase: 0 }];
  const shared = { resume_pc: 1, slots_begin: 0, slots_len: 1, register_count: 5, top: 0, frames_begin: 0, frames_len: 1, flags: 0, pops: 1 };
  t.exit_snapshots = [
    shared,
    { ...shared, resume_pc: 2, flags: 2 },
    { ...shared, resume_pc: 19, slots_begin: 1, register_count: 6, frames_len: 0 },
    { ...shared, resume_pc: 22, slots_len: 0, frames_len: 0, pops: 0 },
    { ...shared, resume_pc: 23, slots_len: 0, frames_len: 0, pops: 2 },
  ];
  // Give five instructions own records and one a merged exit without one.
  for (let i = 0; i < 6; i++) t.instrs[i].snap = i;
  const got = decodeTraceFile(new TraceFileEncoder().encode(file)).traces[0];
  expect(got.glue_pops).toEqual(pops);
  expect(got.exit_snapshots).toEqual(t.exit_snapshots);
  expect(got.exit_snapshot_slots).toEqual(t.exit_snapshot_slots);
  expect(got.exit_frames).toEqual(t.exit_frames);
  expect(traceToView(got).instrs.slice(0, 6).map((ins) => ins.resume)).toEqual([
    null,
    { protoId: 801, pc: 1, pops: 1, pushes: 1, survivorBase: 10, leafBase: 26 },
    { protoId: 801, pc: 2, pops: 1, pushes: 1, survivorBase: 10, leafBase: 26 },
    { protoId: 70_001, pc: 19, pops: 1, pushes: 0, survivorBase: 10, leafBase: 10 },
    { protoId: t.anchor_proto_id, pc: 22, pops: 0, pushes: 0, survivorBase: 16, leafBase: 16 },
    { protoId: 70_002, pc: 23, pops: 2, pushes: 0, survivorBase: 0, leafBase: 0 },
  ]);
});
