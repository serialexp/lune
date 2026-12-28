import { BitStreamEncoder, Endianness } from "./bit-stream.js";
import { SeekableBitStreamDecoder } from "./seekable-bit-stream.js";
import { createReader } from "./binary-reader.js";
import { crc32 } from "./crc32.js";
import { evaluateExpression } from "./expression-evaluator.js";
import { BinSchemaError, ErrorCode } from "./errors.js";

export interface ConstIntInput {
  /**
   * 64-bit Signed Integer
   * Fixed-width 64-bit signed integer (-9223372036854775808 to 9223372036854775807). Respects endianness configuration.
   */
  v: bigint;
}

export interface ConstIntOutput {
  /**
   * 64-bit Signed Integer
   * Fixed-width 64-bit signed integer (-9223372036854775808 to 9223372036854775807). Respects endianness configuration.
   */
  v: bigint;
}

export type ConstInt = ConstIntOutput;

export class ConstIntEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: ConstIntInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeInt64(value.v, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a ConstInt value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: ConstInt): number {
    return 8; // v
  }
}

export class ConstIntDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): ConstIntOutput {
    const value: any = {};

    value.v = this.readInt64("little_endian");
    return value;
  }
}

export interface ConstFloatInput {
  /**
   * 64-bit Floating Point
   * IEEE 754 double-precision floating point (64-bit). Provides ~15 decimal digits of precision.
   */
  v: number;
}

export interface ConstFloatOutput {
  /**
   * 64-bit Floating Point
   * IEEE 754 double-precision floating point (64-bit). Provides ~15 decimal digits of precision.
   */
  v: number;
}

export type ConstFloat = ConstFloatOutput;

export class ConstFloatEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: ConstFloatInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeFloat64(value.v, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a ConstFloat value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: ConstFloat): number {
    return 8; // v
  }
}

export class ConstFloatDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): ConstFloatOutput {
    const value: any = {};

    value.v = this.readFloat64("little_endian");
    return value;
  }
}

export interface ConstBoolInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  v: number;
}

export interface ConstBoolOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  v: number;
}

export type ConstBool = ConstBoolOutput;

export class ConstBoolEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: ConstBoolInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.v);
    return this.finish();
  }

  /**
   * Calculate the encoded size of a ConstBool value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: ConstBool): number {
    return 1; // v
  }
}

export class ConstBoolDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): ConstBoolOutput {
    const value: any = {};

    value.v = this.readUint8();
    return value;
  }
}

export interface ConstNilInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  pad: number;
}

export interface ConstNilOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  pad: number;
}

export type ConstNil = ConstNilOutput;

export class ConstNilEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: ConstNilInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.pad);
    return this.finish();
  }

  /**
   * Calculate the encoded size of a ConstNil value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: ConstNil): number {
    return 1; // pad
  }
}

export class ConstNilDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): ConstNilOutput {
    const value: any = {};

    value.pad = this.readUint8();
    return value;
  }
}

/**
 * A heap string constant: the raw bytes (mahina strings are byte strings, not necessarily UTF-8).
 */
export interface ConstStringInput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  v: number[];
}

/**
 * A heap string constant: the raw bytes (mahina strings are byte strings, not necessarily UTF-8).
 */
export interface ConstStringOutput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  v: number[];
}

export type ConstString = ConstStringOutput;

export class ConstStringEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: ConstStringInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.v.length, "little_endian");
    for (let value_v__iter_index = 0; value_v__iter_index < value.v.length; value_v__iter_index++) {
      const value_v__iter = value.v[value_v__iter_index];
      this.writeUint8(value_v__iter);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a ConstString value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: ConstString): number {
    let size = 0;
    // v: bytes (kind: length_prefixed)
    size += value.v.length;
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class ConstStringDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): ConstStringOutput {
    const value: any = {};

    value.v = [];
    const v_length = this.readUint32("little_endian");
    for (let i = 0; i < v_length; i++) {
      let v__iter: any;
      v__iter = this.readUint8();
      value.v.push(v__iter);
    }
    return value;
  }
}

/**
 * A trace constant. `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4). A heap_ref const is always a string (tables/closures are never compile-time constants).
 */
export interface ConstValueInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  tag: number;
  /**
   * Discriminated Union
   * Type that can be one of several variants, chosen based on a discriminator value. Supports peek-based (read ahead) or field-based (reference earlier field) discrimination.
   *
   * @remarks
   *
   * Discriminator: field 'tag'
   * Variants: 5
   * - ConstNil (when value === 0)
   * - ConstBool (when value === 1)
   * - ConstInt (when value === 2)
   * - ConstFloat (when value === 3)
   * - ConstString (when value === 4)
   */
  body: { type: 'ConstNil'; value: ConstNilInput } | { type: 'ConstBool'; value: ConstBoolInput } | { type: 'ConstInt'; value: ConstIntInput } | { type: 'ConstFloat'; value: ConstFloatInput } | { type: 'ConstString'; value: ConstStringInput };
}

/**
 * A trace constant. `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4). A heap_ref const is always a string (tables/closures are never compile-time constants).
 */
export interface ConstValueOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  tag: number;
  /**
   * Discriminated Union
   * Type that can be one of several variants, chosen based on a discriminator value. Supports peek-based (read ahead) or field-based (reference earlier field) discrimination.
   *
   * @remarks
   *
   * Discriminator: field 'tag'
   * Variants: 5
   * - ConstNil (when value === 0)
   * - ConstBool (when value === 1)
   * - ConstInt (when value === 2)
   * - ConstFloat (when value === 3)
   * - ConstString (when value === 4)
   */
  body: { type: 'ConstNil'; value: ConstNilOutput } | { type: 'ConstBool'; value: ConstBoolOutput } | { type: 'ConstInt'; value: ConstIntOutput } | { type: 'ConstFloat'; value: ConstFloatOutput } | { type: 'ConstString'; value: ConstStringOutput };
}

export type ConstValue = ConstValueOutput;

/**
 * Variant tags for ConstValue.body
 */
export const enum ConstValueBodyVariant {
  ConstNil = 'ConstNil',
  ConstBool = 'ConstBool',
  ConstInt = 'ConstInt',
  ConstFloat = 'ConstFloat',
  ConstString = 'ConstString',
}

export class ConstValueEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: ConstValueInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.tag);
    if (value.body.type === 'ConstNil') {
      const encoder_value = new ConstNilEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstBool') {
      const encoder_value = new ConstBoolEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstInt') {
      const encoder_value = new ConstIntEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstFloat') {
      const encoder_value = new ConstFloatEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstString') {
      const encoder_value = new ConstStringEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown variant type: ${(value.body as any).type}`);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a ConstValue value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: ConstValue): number {
    let size = 0;
    size += 1; // tag
    if (value.body.type === 'ConstNil') {
      const _enc = new ConstNilEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstBool') {
      const _enc = new ConstBoolEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstInt') {
      const _enc = new ConstIntEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstFloat') {
      const _enc = new ConstFloatEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstString') {
      const _enc = new ConstStringEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown variant type for body: ${(value.body as any).type}`);
    }
    return size;
  }
}

export class ConstValueDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): ConstValueOutput {
    const value: any = {};

    value.tag = this.readUint8();
    if (value.tag === 0) {
      const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstNil', value: payload };
    }
    else if (value.tag === 1) {
      const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstBool', value: payload };
    }
    else if (value.tag === 2) {
      const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstInt', value: payload };
    }
    else if (value.tag === 3) {
      const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstFloat', value: payload };
    }
    else if (value.tag === 4) {
      const decoder = new ConstStringDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstString', value: payload };
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${value.tag}`);
    }
    return value;
  }
}

/**
 * One SSA instruction: op, two operand refs, aux immediate, observed type, snapshot index, and `ord` (wire v6): the ordinal of the guest bytecode whose recording emitted it, an index into the trace's `src_by_ord` (0 = none — the entry prologue, the φ block and terminal, or a trace without the map).
 */
export interface IrInstrInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  op: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  a: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  b: number;
  /**
   * 32-bit Signed Integer
   * Fixed-width 32-bit signed integer (-2147483648 to 2147483647). Respects endianness configuration.
   */
  aux: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  ty: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  snap: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ord: number;
}

/**
 * One SSA instruction: op, two operand refs, aux immediate, observed type, snapshot index, and `ord` (wire v6): the ordinal of the guest bytecode whose recording emitted it, an index into the trace's `src_by_ord` (0 = none — the entry prologue, the φ block and terminal, or a trace without the map).
 */
export interface IrInstrOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  op: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  a: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  b: number;
  /**
   * 32-bit Signed Integer
   * Fixed-width 32-bit signed integer (-2147483648 to 2147483647). Respects endianness configuration.
   */
  aux: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  ty: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  snap: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ord: number;
}

export type IrInstr = IrInstrOutput;

export class IrInstrEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: IrInstrInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.op);
    this.writeUint16(value.a, "little_endian");
    this.writeUint16(value.b, "little_endian");
    this.writeInt32(value.aux, "little_endian");
    this.writeUint8(value.ty);
    this.writeUint32(value.snap, "little_endian");
    this.writeUint16(value.ord, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a IrInstr value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: IrInstr): number {
    return 16; // op + a + b + aux + ty + snap + ord
  }
}

export class IrInstrDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): IrInstrOutput {
    const value: any = {};

    value.op = this.readUint8();
    value.a = this.readUint16("little_endian");
    value.b = this.readUint16("little_endian");
    value.aux = this.readInt32("little_endian");
    value.ty = this.readUint8();
    value.snap = this.readUint32("little_endian");
    value.ord = this.readUint16("little_endian");
    return value;
  }
}

/**
 * A guest bytecode position: the proto's stable id and the bytecode index within it. The visualiser resolves it to a source line through the program's disassembly.
 */
export interface SourcePointInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  proto_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  pc: number;
}

/**
 * A guest bytecode position: the proto's stable id and the bytecode index within it. The visualiser resolves it to a source line through the program's disassembly.
 */
export interface SourcePointOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  proto_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  pc: number;
}

export type SourcePoint = SourcePointOutput;

export class SourcePointEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: SourcePointInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.proto_id, "little_endian");
    this.writeUint32(value.pc, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a SourcePoint value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: SourcePoint): number {
    return 8; // proto_id + pc
  }
}

export class SourcePointDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): SourcePointOutput {
    const value: any = {};

    value.proto_id = this.readUint32("little_endian");
    value.pc = this.readUint32("little_endian");
    return value;
  }
}

/**
 * One snapshot record (src/trace_snapshot.zig `Snapshot`, wire v7): resume at guest pc `resume_pc` with the slot vector `slots[slots_begin .. slots_begin + slots_len]` in `Trace.exit_snapshot_slots`. `register_count` is the innermost frame's window width; slots are relative to the anchor's base, or for glue to the terminal common ancestor's base. `flags` bit 0 is `coherent` (doc 63 §5.2: the slab already holds the resume state, no vector), bit 1 is `post` (doc 89 §6.7: the record resumes PAST the bytecode whose exit carries it). Wire v10 (doc 89 §6.18): the inlined frames live at the exit are `frames[frames_begin .. frames_begin + frames_len]` in `Trace.exit_frames`, outermost first, and `resume_pc` is local to the restored leaf. Wire v12: `top` is zero when absent, otherwise one plus the exclusive end of a pending multret span relative to the leaf. Wire v13 (doc 89 §6.18 F2): `pops` counts the prefix of `Trace.glue_pops` executed at this exit. If `frames_len` is zero, the leaf is the surviving real frame: the anchor if `pops` is zero, otherwise the last popped frame's parent.
 */
export interface SnapRecordInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  resume_pc: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  slots_begin: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  slots_len: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  register_count: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  top: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  frames_begin: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  frames_len: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  flags: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  pops: number;
}

/**
 * One snapshot record (src/trace_snapshot.zig `Snapshot`, wire v7): resume at guest pc `resume_pc` with the slot vector `slots[slots_begin .. slots_begin + slots_len]` in `Trace.exit_snapshot_slots`. `register_count` is the innermost frame's window width; slots are relative to the anchor's base, or for glue to the terminal common ancestor's base. `flags` bit 0 is `coherent` (doc 63 §5.2: the slab already holds the resume state, no vector), bit 1 is `post` (doc 89 §6.7: the record resumes PAST the bytecode whose exit carries it). Wire v10 (doc 89 §6.18): the inlined frames live at the exit are `frames[frames_begin .. frames_begin + frames_len]` in `Trace.exit_frames`, outermost first, and `resume_pc` is local to the restored leaf. Wire v12: `top` is zero when absent, otherwise one plus the exclusive end of a pending multret span relative to the leaf. Wire v13 (doc 89 §6.18 F2): `pops` counts the prefix of `Trace.glue_pops` executed at this exit. If `frames_len` is zero, the leaf is the surviving real frame: the anchor if `pops` is zero, otherwise the last popped frame's parent.
 */
export interface SnapRecordOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  resume_pc: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  slots_begin: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  slots_len: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  register_count: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  top: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  frames_begin: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  frames_len: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  flags: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  pops: number;
}

export type SnapRecord = SnapRecordOutput;

export class SnapRecordEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: SnapRecordInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.resume_pc, "little_endian");
    this.writeUint32(value.slots_begin, "little_endian");
    this.writeUint32(value.slots_len, "little_endian");
    this.writeUint16(value.register_count, "little_endian");
    this.writeUint16(value.top, "little_endian");
    this.writeUint32(value.frames_begin, "little_endian");
    this.writeUint8(value.frames_len);
    this.writeUint8(value.flags);
    this.writeUint8(value.pops);
    return this.finish();
  }

  /**
   * Calculate the encoded size of a SnapRecord value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: SnapRecord): number {
    return 23; // resume_pc + slots_begin + slots_len + register_count + top + frames_begin + frames_len + flags + pops
  }
}

export class SnapRecordDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): SnapRecordOutput {
    const value: any = {};

    value.resume_pc = this.readUint32("little_endian");
    value.slots_begin = this.readUint32("little_endian");
    value.slots_len = this.readUint32("little_endian");
    value.register_count = this.readUint16("little_endian");
    value.top = this.readUint16("little_endian");
    value.frames_begin = this.readUint32("little_endian");
    value.frames_len = this.readUint8();
    value.flags = this.readUint8();
    value.pops = this.readUint8();
    return value;
  }
}

/**
 * One inlined call frame a snapshot record pushes (src/trace_snapshot.zig `FrameRecord`, doc 89 §6.18, wire v10), as tier 0's own push for that call site stores it. `proto_id` is the stable id of the frame's proto, `base_off` its base above the anchor's base (for glue, above the terminal common ancestor's base), `caller_pc` the caller's frozen pc, and `closure` the SSA instruction holding the frame's closure. `ret_dest`/`ret_count` are tier 0's return wiring, or the continuation's cursor and span on a finish_op frame. `protect`: none=0, pcall=1, xpcall=2. `cont`: none=0, finish_op=1 (a metamethod handler's frame), whose `phase` is 0 or 1.
 */
export interface SnapFrameInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  proto_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  base_off: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  caller_pc: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  closure: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_dest: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_count: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  protect: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  cont: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  phase: number;
}

/**
 * One inlined call frame a snapshot record pushes (src/trace_snapshot.zig `FrameRecord`, doc 89 §6.18, wire v10), as tier 0's own push for that call site stores it. `proto_id` is the stable id of the frame's proto, `base_off` its base above the anchor's base (for glue, above the terminal common ancestor's base), `caller_pc` the caller's frozen pc, and `closure` the SSA instruction holding the frame's closure. `ret_dest`/`ret_count` are tier 0's return wiring, or the continuation's cursor and span on a finish_op frame. `protect`: none=0, pcall=1, xpcall=2. `cont`: none=0, finish_op=1 (a metamethod handler's frame), whose `phase` is 0 or 1.
 */
export interface SnapFrameOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  proto_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  base_off: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  caller_pc: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  closure: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_dest: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_count: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  protect: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  cont: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  phase: number;
}

export type SnapFrame = SnapFrameOutput;

export class SnapFrameEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: SnapFrameInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.proto_id, "little_endian");
    this.writeUint32(value.base_off, "little_endian");
    this.writeUint32(value.caller_pc, "little_endian");
    this.writeUint16(value.closure, "little_endian");
    this.writeUint16(value.ret_dest, "little_endian");
    this.writeUint16(value.ret_count, "little_endian");
    this.writeUint8(value.protect);
    this.writeUint8(value.cont);
    this.writeUint8(value.phase);
    return this.finish();
  }

  /**
   * Calculate the encoded size of a SnapFrame value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: SnapFrame): number {
    return 21; // proto_id + base_off + caller_pc + closure + ret_dest + ret_count + protect + cont + phase
  }
}

export class SnapFrameDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): SnapFrameOutput {
    const value: any = {};

    value.proto_id = this.readUint32("little_endian");
    value.base_off = this.readUint32("little_endian");
    value.caller_pc = this.readUint32("little_endian");
    value.closure = this.readUint16("little_endian");
    value.ret_dest = this.readUint16("little_endian");
    value.ret_count = this.readUint16("little_endian");
    value.protect = this.readUint8();
    value.cont = this.readUint8();
    value.phase = this.readUint8();
    return value;
  }
}

/**
 * One return from a frame real at glue entry (wire v13, doc 89 §6.18 F2). `parent_proto_id` names the surviving caller, `parent_resume_pc` is where the return resumes that caller, `shift` is the distance from its base to the departing frame's base, and `ret_dest`/`ret_count` are the return destination and fixed count in the caller.
 */
export interface GluePopInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  parent_proto_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  parent_resume_pc: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  shift: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_dest: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_count: number;
}

/**
 * One return from a frame real at glue entry (wire v13, doc 89 §6.18 F2). `parent_proto_id` names the surviving caller, `parent_resume_pc` is where the return resumes that caller, `shift` is the distance from its base to the departing frame's base, and `ret_dest`/`ret_count` are the return destination and fixed count in the caller.
 */
export interface GluePopOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  parent_proto_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  parent_resume_pc: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  shift: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_dest: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_count: number;
}

export type GluePop = GluePopOutput;

export class GluePopEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: GluePopInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.parent_proto_id, "little_endian");
    this.writeUint32(value.parent_resume_pc, "little_endian");
    this.writeUint16(value.shift, "little_endian");
    this.writeUint16(value.ret_dest, "little_endian");
    this.writeUint16(value.ret_count, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a GluePop value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: GluePop): number {
    return 14; // parent_proto_id + parent_resume_pc + shift + ret_dest + ret_count
  }
}

export class GluePopDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): GluePopOutput {
    const value: any = {};

    value.parent_proto_id = this.readUint32("little_endian");
    value.parent_resume_pc = this.readUint32("little_endian");
    value.shift = this.readUint16("little_endian");
    value.ret_dest = this.readUint16("little_endian");
    value.ret_count = this.readUint16("little_endian");
    return value;
  }
}

/**
 * One captured register in a snapshot vector (src/trace_snapshot.zig `SnapshotSlot`): activation-relative `slot` takes the value of SSA instruction `ref` at the exit.
 */
export interface SnapSlotInput {
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  slot: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ref: number;
}

/**
 * One captured register in a snapshot vector (src/trace_snapshot.zig `SnapshotSlot`): activation-relative `slot` takes the value of SSA instruction `ref` at the exit.
 */
export interface SnapSlotOutput {
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  slot: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ref: number;
}

export type SnapSlot = SnapSlotOutput;

export class SnapSlotEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: SnapSlotInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint16(value.slot, "little_endian");
    this.writeUint16(value.ref, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a SnapSlot value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: SnapSlot): number {
    return 4; // slot + ref
  }
}

export class SnapSlotDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): SnapSlotOutput {
    const value: any = {};

    value.slot = this.readUint16("little_endian");
    value.ref = this.readUint16("little_endian");
    return value;
  }
}

/**
 * A committed, cached trace. The anchor is a stable proto id (assigned at compile time) plus the loop-header pc; the in-memory *const Proto pointer is never serialized. `peeled` (doc 39, wire v3): 1 when the trace was committed from a type-stabilizing peel — its preheader run-once region is a REAL tier-0 iteration, so the first back-edge completes two iterations and a zero-completion deopt replays from the entry state. Semantic, not inferable from the marker (an LICM preheader completes zero iterations). `id` (doc 61 §7.1, wire v5): the trace's stable `Trace.id`, never reused; execution logs join to their trace by it. `src_by_ord` (wire v6): ordinal → the bytecode it stands for (entry 0 unused), so `instrs[i].ord` maps an instruction to its source; empty when the recording kept no map. Wire v7 (doc 89 §6.10) carries the exit contract: `deopt_mode` (src/trace_snapshot.zig `DeoptMode`: entry_replay=0, committed=2; 1 was `precise`, retired at v9) says how an exit resumes. An instruction's one-based `snap` indexes `exit_snapshots`, the record its exit restores, on a committed trace; on an entry_replay trace every exit re-enters at the anchor and `snap` is 0. `exit_snap_by_ord[ord]` is the one-based exit snapshot of the bytecode with ordinal `ord` (0 = none). Wire v8 (doc 89 §6.17): one record store; v7's separate precise `snapshots`/`snapshot_slots` are gone. Wire v9 (doc 89 §6.17 P2): one mode. `inline_effects` is 1 on a committed trace recorded with its effects in guest order (table allocations, general stores, host calls: what `deopt_mode` 1 was); every exit of it that names a record restores it. Wire v10 (doc 89 §6.18): `exit_frames` holds the inlined frame stacks the records of `exit_snapshots` name; records may share a stack. Wire v11 (doc 89 §6.19): `entry_frames` holds the inlined frames, outermost first, that are open where the trace starts (each `closure` is 0: it belongs to one run), and `entry_pc` the pc of the innermost one's proto the trace starts at. When `entry_frames` is not empty, `anchor_pc` is only an identity (bit 30 and a per-VM index); `anchor_proto_id` is still the root frame's proto. Otherwise `entry_pc` is 0. Wire v13 (doc 89 §6.18 F2): `glue_pops` is the terminal pop sequence, from the initial callee down to the common ancestor, and is empty on non-glue traces. An exit that executed `pops` returns has a surviving frame base offset B equal to the sum of the remaining shifts in `glue_pops[pops..]`; if it pushes frames, the leaf base is the last pushed frame's `base_off` instead.
 */
export interface TraceInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  anchor_proto_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  anchor_pc: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  peeled: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  instrs: IrInstrInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  consts: ConstValueInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  entry_slots: number[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  src_by_ord: SourcePointInput[];
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  deopt_mode: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  inline_effects: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  exit_snapshots: SnapRecordInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  exit_snapshot_slots: SnapSlotInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  exit_frames: SnapFrameInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  exit_snap_by_ord: number[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  entry_pc: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  entry_frames: SnapFrameInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  glue_pops: GluePopInput[];
}

/**
 * A committed, cached trace. The anchor is a stable proto id (assigned at compile time) plus the loop-header pc; the in-memory *const Proto pointer is never serialized. `peeled` (doc 39, wire v3): 1 when the trace was committed from a type-stabilizing peel — its preheader run-once region is a REAL tier-0 iteration, so the first back-edge completes two iterations and a zero-completion deopt replays from the entry state. Semantic, not inferable from the marker (an LICM preheader completes zero iterations). `id` (doc 61 §7.1, wire v5): the trace's stable `Trace.id`, never reused; execution logs join to their trace by it. `src_by_ord` (wire v6): ordinal → the bytecode it stands for (entry 0 unused), so `instrs[i].ord` maps an instruction to its source; empty when the recording kept no map. Wire v7 (doc 89 §6.10) carries the exit contract: `deopt_mode` (src/trace_snapshot.zig `DeoptMode`: entry_replay=0, committed=2; 1 was `precise`, retired at v9) says how an exit resumes. An instruction's one-based `snap` indexes `exit_snapshots`, the record its exit restores, on a committed trace; on an entry_replay trace every exit re-enters at the anchor and `snap` is 0. `exit_snap_by_ord[ord]` is the one-based exit snapshot of the bytecode with ordinal `ord` (0 = none). Wire v8 (doc 89 §6.17): one record store; v7's separate precise `snapshots`/`snapshot_slots` are gone. Wire v9 (doc 89 §6.17 P2): one mode. `inline_effects` is 1 on a committed trace recorded with its effects in guest order (table allocations, general stores, host calls: what `deopt_mode` 1 was); every exit of it that names a record restores it. Wire v10 (doc 89 §6.18): `exit_frames` holds the inlined frame stacks the records of `exit_snapshots` name; records may share a stack. Wire v11 (doc 89 §6.19): `entry_frames` holds the inlined frames, outermost first, that are open where the trace starts (each `closure` is 0: it belongs to one run), and `entry_pc` the pc of the innermost one's proto the trace starts at. When `entry_frames` is not empty, `anchor_pc` is only an identity (bit 30 and a per-VM index); `anchor_proto_id` is still the root frame's proto. Otherwise `entry_pc` is 0. Wire v13 (doc 89 §6.18 F2): `glue_pops` is the terminal pop sequence, from the initial callee down to the common ancestor, and is empty on non-glue traces. An exit that executed `pops` returns has a surviving frame base offset B equal to the sum of the remaining shifts in `glue_pops[pops..]`; if it pushes frames, the leaf base is the last pushed frame's `base_off` instead.
 */
export interface TraceOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  anchor_proto_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  anchor_pc: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  peeled: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  instrs: IrInstrOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  consts: ConstValueOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  entry_slots: number[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  src_by_ord: SourcePointOutput[];
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  deopt_mode: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  inline_effects: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  exit_snapshots: SnapRecordOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  exit_snapshot_slots: SnapSlotOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  exit_frames: SnapFrameOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  exit_snap_by_ord: number[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  entry_pc: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  entry_frames: SnapFrameOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  glue_pops: GluePopOutput[];
}

export type Trace = TraceOutput;

export class TraceEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: TraceInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.id, "little_endian");
    this.writeUint32(value.anchor_proto_id, "little_endian");
    this.writeUint32(value.anchor_pc, "little_endian");
    this.writeUint8(value.peeled);
    this.writeUint16(value.instrs.length, "little_endian");
    for (let value_instrs__iter_index = 0; value_instrs__iter_index < value.instrs.length; value_instrs__iter_index++) {
      const value_instrs__iter = value.instrs[value_instrs__iter_index];
      const encoder_value_instrs__iter = new IrInstrEncoder();
      const encoded_value_instrs__iter = encoder_value_instrs__iter.encode(value_instrs__iter);
      for (const byte of encoded_value_instrs__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint16(value.consts.length, "little_endian");
    for (let value_consts__iter_index = 0; value_consts__iter_index < value.consts.length; value_consts__iter_index++) {
      const value_consts__iter = value.consts[value_consts__iter_index];
      const encoder_value_consts__iter = new ConstValueEncoder();
      const encoded_value_consts__iter = encoder_value_consts__iter.encode(value_consts__iter);
      for (const byte of encoded_value_consts__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint16(value.entry_slots.length, "little_endian");
    for (let value_entry_slots__iter_index = 0; value_entry_slots__iter_index < value.entry_slots.length; value_entry_slots__iter_index++) {
      const value_entry_slots__iter = value.entry_slots[value_entry_slots__iter_index];
      this.writeUint16(value_entry_slots__iter, "little_endian");
    }
    this.writeUint32(value.src_by_ord.length, "little_endian");
    for (let value_src_by_ord__iter_index = 0; value_src_by_ord__iter_index < value.src_by_ord.length; value_src_by_ord__iter_index++) {
      const value_src_by_ord__iter = value.src_by_ord[value_src_by_ord__iter_index];
      const encoder_value_src_by_ord__iter = new SourcePointEncoder();
      const encoded_value_src_by_ord__iter = encoder_value_src_by_ord__iter.encode(value_src_by_ord__iter);
      for (const byte of encoded_value_src_by_ord__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint8(value.deopt_mode);
    this.writeUint8(value.inline_effects);
    this.writeUint32(value.exit_snapshots.length, "little_endian");
    for (let value_exit_snapshots__iter_index = 0; value_exit_snapshots__iter_index < value.exit_snapshots.length; value_exit_snapshots__iter_index++) {
      const value_exit_snapshots__iter = value.exit_snapshots[value_exit_snapshots__iter_index];
      const encoder_value_exit_snapshots__iter = new SnapRecordEncoder();
      const encoded_value_exit_snapshots__iter = encoder_value_exit_snapshots__iter.encode(value_exit_snapshots__iter);
      for (const byte of encoded_value_exit_snapshots__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint32(value.exit_snapshot_slots.length, "little_endian");
    for (let value_exit_snapshot_slots__iter_index = 0; value_exit_snapshot_slots__iter_index < value.exit_snapshot_slots.length; value_exit_snapshot_slots__iter_index++) {
      const value_exit_snapshot_slots__iter = value.exit_snapshot_slots[value_exit_snapshot_slots__iter_index];
      const encoder_value_exit_snapshot_slots__iter = new SnapSlotEncoder();
      const encoded_value_exit_snapshot_slots__iter = encoder_value_exit_snapshot_slots__iter.encode(value_exit_snapshot_slots__iter);
      for (const byte of encoded_value_exit_snapshot_slots__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint32(value.exit_frames.length, "little_endian");
    for (let value_exit_frames__iter_index = 0; value_exit_frames__iter_index < value.exit_frames.length; value_exit_frames__iter_index++) {
      const value_exit_frames__iter = value.exit_frames[value_exit_frames__iter_index];
      const encoder_value_exit_frames__iter = new SnapFrameEncoder();
      const encoded_value_exit_frames__iter = encoder_value_exit_frames__iter.encode(value_exit_frames__iter);
      for (const byte of encoded_value_exit_frames__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint32(value.exit_snap_by_ord.length, "little_endian");
    for (let value_exit_snap_by_ord__iter_index = 0; value_exit_snap_by_ord__iter_index < value.exit_snap_by_ord.length; value_exit_snap_by_ord__iter_index++) {
      const value_exit_snap_by_ord__iter = value.exit_snap_by_ord[value_exit_snap_by_ord__iter_index];
      this.writeUint32(value_exit_snap_by_ord__iter, "little_endian");
    }
    this.writeUint32(value.entry_pc, "little_endian");
    this.writeUint8(value.entry_frames.length);
    for (let value_entry_frames__iter_index = 0; value_entry_frames__iter_index < value.entry_frames.length; value_entry_frames__iter_index++) {
      const value_entry_frames__iter = value.entry_frames[value_entry_frames__iter_index];
      const encoder_value_entry_frames__iter = new SnapFrameEncoder();
      const encoded_value_entry_frames__iter = encoder_value_entry_frames__iter.encode(value_entry_frames__iter);
      for (const byte of encoded_value_entry_frames__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint8(value.glue_pops.length);
    for (let value_glue_pops__iter_index = 0; value_glue_pops__iter_index < value.glue_pops.length; value_glue_pops__iter_index++) {
      const value_glue_pops__iter = value.glue_pops[value_glue_pops__iter_index];
      const encoder_value_glue_pops__iter = new GluePopEncoder();
      const encoded_value_glue_pops__iter = encoder_value_glue_pops__iter.encode(value_glue_pops__iter);
      for (const byte of encoded_value_glue_pops__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a Trace value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: Trace): number {
    let size = 0;
    size += 13; // id + anchor_proto_id + anchor_pc + peeled
    // instrs: array (kind: length_prefixed)
    for (const item of value.instrs) {
      const instrs_itemEncoder = new IrInstrEncoder();
      size += instrs_itemEncoder.calculateSize(item);
    }
    size += 2; // length prefix (uint16)
    // consts: array (kind: length_prefixed)
    for (const item of value.consts) {
      const consts_itemEncoder = new ConstValueEncoder();
      size += consts_itemEncoder.calculateSize(item);
    }
    size += 2; // length prefix (uint16)
    // entry_slots: array (kind: length_prefixed)
    for (const item of value.entry_slots) {
      size += 2;
    }
    size += 2; // length prefix (uint16)
    // src_by_ord: array (kind: length_prefixed)
    for (const item of value.src_by_ord) {
      const src_by_ord_itemEncoder = new SourcePointEncoder();
      size += src_by_ord_itemEncoder.calculateSize(item);
    }
    size += 6; // length prefix (uint32) + deopt_mode + inline_effects
    // exit_snapshots: array (kind: length_prefixed)
    for (const item of value.exit_snapshots) {
      const exit_snapshots_itemEncoder = new SnapRecordEncoder();
      size += exit_snapshots_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    // exit_snapshot_slots: array (kind: length_prefixed)
    for (const item of value.exit_snapshot_slots) {
      const exit_snapshot_slots_itemEncoder = new SnapSlotEncoder();
      size += exit_snapshot_slots_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    // exit_frames: array (kind: length_prefixed)
    for (const item of value.exit_frames) {
      const exit_frames_itemEncoder = new SnapFrameEncoder();
      size += exit_frames_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    // exit_snap_by_ord: array (kind: length_prefixed)
    for (const item of value.exit_snap_by_ord) {
      size += 4;
    }
    size += 8; // length prefix (uint32) + entry_pc
    // entry_frames: array (kind: length_prefixed)
    for (const item of value.entry_frames) {
      const entry_frames_itemEncoder = new SnapFrameEncoder();
      size += entry_frames_itemEncoder.calculateSize(item);
    }
    size += 1; // length prefix (uint8)
    // glue_pops: array (kind: length_prefixed)
    for (const item of value.glue_pops) {
      const glue_pops_itemEncoder = new GluePopEncoder();
      size += glue_pops_itemEncoder.calculateSize(item);
    }
    size += 1; // length prefix (uint8)
    return size;
  }
}

export class TraceDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): TraceOutput {
    const value: any = {};

    value.id = this.readUint32("little_endian");
    value.anchor_proto_id = this.readUint32("little_endian");
    value.anchor_pc = this.readUint32("little_endian");
    value.peeled = this.readUint8();
    value.instrs = [];
    const instrs_length = this.readUint16("little_endian");
    for (let i = 0; i < instrs_length; i++) {
      let instrs__iter: any;
      instrs__iter = {};
      instrs__iter.op = this.readUint8();
      instrs__iter.a = this.readUint16("little_endian");
      instrs__iter.b = this.readUint16("little_endian");
      instrs__iter.aux = this.readInt32("little_endian");
      instrs__iter.ty = this.readUint8();
      instrs__iter.snap = this.readUint32("little_endian");
      instrs__iter.ord = this.readUint16("little_endian");
      value.instrs.push(instrs__iter);
    }
    value.consts = [];
    const consts_length = this.readUint16("little_endian");
    for (let i = 0; i < consts_length; i++) {
      let consts__iter: any;
      consts__iter = {};
      consts__iter.tag = this.readUint8();
      if (consts__iter.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), consts__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        consts__iter.body = { type: 'ConstNil', value: payload };
      }
      else if (consts__iter.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), consts__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        consts__iter.body = { type: 'ConstBool', value: payload };
      }
      else if (consts__iter.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), consts__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        consts__iter.body = { type: 'ConstInt', value: payload };
      }
      else if (consts__iter.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), consts__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        consts__iter.body = { type: 'ConstFloat', value: payload };
      }
      else if (consts__iter.tag === 4) {
        const decoder = new ConstStringDecoder(this.bytes.slice(this.byteOffset), consts__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        consts__iter.body = { type: 'ConstString', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${consts__iter.tag}`);
      }
      value.consts.push(consts__iter);
    }
    value.entry_slots = [];
    const entry_slots_length = this.readUint16("little_endian");
    for (let i = 0; i < entry_slots_length; i++) {
      let entry_slots__iter: any;
      entry_slots__iter = this.readUint16("little_endian");
      value.entry_slots.push(entry_slots__iter);
    }
    value.src_by_ord = [];
    const src_by_ord_length = this.readUint32("little_endian");
    for (let i = 0; i < src_by_ord_length; i++) {
      let src_by_ord__iter: any;
      src_by_ord__iter = {};
      src_by_ord__iter.proto_id = this.readUint32("little_endian");
      src_by_ord__iter.pc = this.readUint32("little_endian");
      value.src_by_ord.push(src_by_ord__iter);
    }
    value.deopt_mode = this.readUint8();
    value.inline_effects = this.readUint8();
    value.exit_snapshots = [];
    const exit_snapshots_length = this.readUint32("little_endian");
    for (let i = 0; i < exit_snapshots_length; i++) {
      let exit_snapshots__iter: any;
      exit_snapshots__iter = {};
      exit_snapshots__iter.resume_pc = this.readUint32("little_endian");
      exit_snapshots__iter.slots_begin = this.readUint32("little_endian");
      exit_snapshots__iter.slots_len = this.readUint32("little_endian");
      exit_snapshots__iter.register_count = this.readUint16("little_endian");
      exit_snapshots__iter.top = this.readUint16("little_endian");
      exit_snapshots__iter.frames_begin = this.readUint32("little_endian");
      exit_snapshots__iter.frames_len = this.readUint8();
      exit_snapshots__iter.flags = this.readUint8();
      exit_snapshots__iter.pops = this.readUint8();
      value.exit_snapshots.push(exit_snapshots__iter);
    }
    value.exit_snapshot_slots = [];
    const exit_snapshot_slots_length = this.readUint32("little_endian");
    for (let i = 0; i < exit_snapshot_slots_length; i++) {
      let exit_snapshot_slots__iter: any;
      exit_snapshot_slots__iter = {};
      exit_snapshot_slots__iter.slot = this.readUint16("little_endian");
      exit_snapshot_slots__iter.ref = this.readUint16("little_endian");
      value.exit_snapshot_slots.push(exit_snapshot_slots__iter);
    }
    value.exit_frames = [];
    const exit_frames_length = this.readUint32("little_endian");
    for (let i = 0; i < exit_frames_length; i++) {
      let exit_frames__iter: any;
      exit_frames__iter = {};
      exit_frames__iter.proto_id = this.readUint32("little_endian");
      exit_frames__iter.base_off = this.readUint32("little_endian");
      exit_frames__iter.caller_pc = this.readUint32("little_endian");
      exit_frames__iter.closure = this.readUint16("little_endian");
      exit_frames__iter.ret_dest = this.readUint16("little_endian");
      exit_frames__iter.ret_count = this.readUint16("little_endian");
      exit_frames__iter.protect = this.readUint8();
      exit_frames__iter.cont = this.readUint8();
      exit_frames__iter.phase = this.readUint8();
      value.exit_frames.push(exit_frames__iter);
    }
    value.exit_snap_by_ord = [];
    const exit_snap_by_ord_length = this.readUint32("little_endian");
    for (let i = 0; i < exit_snap_by_ord_length; i++) {
      let exit_snap_by_ord__iter: any;
      exit_snap_by_ord__iter = this.readUint32("little_endian");
      value.exit_snap_by_ord.push(exit_snap_by_ord__iter);
    }
    value.entry_pc = this.readUint32("little_endian");
    value.entry_frames = [];
    const entry_frames_length = this.readUint8();
    for (let i = 0; i < entry_frames_length; i++) {
      let entry_frames__iter: any;
      entry_frames__iter = {};
      entry_frames__iter.proto_id = this.readUint32("little_endian");
      entry_frames__iter.base_off = this.readUint32("little_endian");
      entry_frames__iter.caller_pc = this.readUint32("little_endian");
      entry_frames__iter.closure = this.readUint16("little_endian");
      entry_frames__iter.ret_dest = this.readUint16("little_endian");
      entry_frames__iter.ret_count = this.readUint16("little_endian");
      entry_frames__iter.protect = this.readUint8();
      entry_frames__iter.cont = this.readUint8();
      entry_frames__iter.phase = this.readUint8();
      value.entry_frames.push(entry_frames__iter);
    }
    value.glue_pops = [];
    const glue_pops_length = this.readUint8();
    for (let i = 0; i < glue_pops_length; i++) {
      let glue_pops__iter: any;
      glue_pops__iter = {};
      glue_pops__iter.parent_proto_id = this.readUint32("little_endian");
      glue_pops__iter.parent_resume_pc = this.readUint32("little_endian");
      glue_pops__iter.shift = this.readUint16("little_endian");
      glue_pops__iter.ret_dest = this.readUint16("little_endian");
      glue_pops__iter.ret_count = this.readUint16("little_endian");
      value.glue_pops.push(glue_pops__iter);
    }
    return value;
  }
}

/**
 * The top-level artifact: a version word followed by the whole trace cache. The richer recording header (hash seed, FP mode, env snapshot) belongs with effect-recording and is deferred to a later phase.
 */
export interface TraceFileInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  version: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  traces: TraceInput[];
}

/**
 * The top-level artifact: a version word followed by the whole trace cache. The richer recording header (hash seed, FP mode, env snapshot) belongs with effect-recording and is deferred to a later phase.
 */
export interface TraceFileOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  version: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  traces: TraceOutput[];
}

export type TraceFile = TraceFileOutput;

export class TraceFileEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: TraceFileInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.version, "little_endian");
    this.writeUint32(value.traces.length, "little_endian");
    for (let value_traces__iter_index = 0; value_traces__iter_index < value.traces.length; value_traces__iter_index++) {
      const value_traces__iter = value.traces[value_traces__iter_index];
      const encoder_value_traces__iter = new TraceEncoder();
      const encoded_value_traces__iter = encoder_value_traces__iter.encode(value_traces__iter);
      for (const byte of encoded_value_traces__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a TraceFile value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: TraceFile): number {
    let size = 0;
    size += 4; // version
    // traces: array (kind: length_prefixed)
    for (const item of value.traces) {
      const traces_itemEncoder = new TraceEncoder();
      size += traces_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class TraceFileDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): TraceFileOutput {
    const value: any = {};

    value.version = this.readUint32("little_endian");
    value.traces = [];
    const traces_length = this.readUint32("little_endian");
    for (let i = 0; i < traces_length; i++) {
      let traces__iter: any;
      traces__iter = {};
      traces__iter.id = this.readUint32("little_endian");
      traces__iter.anchor_proto_id = this.readUint32("little_endian");
      traces__iter.anchor_pc = this.readUint32("little_endian");
      traces__iter.peeled = this.readUint8();
      traces__iter.instrs = [];
      const traces__iter_instrs_length = this.readUint16("little_endian");
      for (let i = 0; i < traces__iter_instrs_length; i++) {
        let traces__iter_instrs__iter: any;
        traces__iter_instrs__iter = {};
        traces__iter_instrs__iter.op = this.readUint8();
        traces__iter_instrs__iter.a = this.readUint16("little_endian");
        traces__iter_instrs__iter.b = this.readUint16("little_endian");
        traces__iter_instrs__iter.aux = this.readInt32("little_endian");
        traces__iter_instrs__iter.ty = this.readUint8();
        traces__iter_instrs__iter.snap = this.readUint32("little_endian");
        traces__iter_instrs__iter.ord = this.readUint16("little_endian");
        traces__iter.instrs.push(traces__iter_instrs__iter);
      }
      traces__iter.consts = [];
      const traces__iter_consts_length = this.readUint16("little_endian");
      for (let i = 0; i < traces__iter_consts_length; i++) {
        let traces__iter_consts__iter: any;
        traces__iter_consts__iter = {};
        traces__iter_consts__iter.tag = this.readUint8();
        if (traces__iter_consts__iter.tag === 0) {
          const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), traces__iter_consts__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          traces__iter_consts__iter.body = { type: 'ConstNil', value: payload };
        }
        else if (traces__iter_consts__iter.tag === 1) {
          const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), traces__iter_consts__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          traces__iter_consts__iter.body = { type: 'ConstBool', value: payload };
        }
        else if (traces__iter_consts__iter.tag === 2) {
          const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), traces__iter_consts__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          traces__iter_consts__iter.body = { type: 'ConstInt', value: payload };
        }
        else if (traces__iter_consts__iter.tag === 3) {
          const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), traces__iter_consts__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          traces__iter_consts__iter.body = { type: 'ConstFloat', value: payload };
        }
        else if (traces__iter_consts__iter.tag === 4) {
          const decoder = new ConstStringDecoder(this.bytes.slice(this.byteOffset), traces__iter_consts__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          traces__iter_consts__iter.body = { type: 'ConstString', value: payload };
        } else {
          throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${traces__iter_consts__iter.tag}`);
        }
        traces__iter.consts.push(traces__iter_consts__iter);
      }
      traces__iter.entry_slots = [];
      const traces__iter_entry_slots_length = this.readUint16("little_endian");
      for (let i = 0; i < traces__iter_entry_slots_length; i++) {
        let traces__iter_entry_slots__iter: any;
        traces__iter_entry_slots__iter = this.readUint16("little_endian");
        traces__iter.entry_slots.push(traces__iter_entry_slots__iter);
      }
      traces__iter.src_by_ord = [];
      const traces__iter_src_by_ord_length = this.readUint32("little_endian");
      for (let i = 0; i < traces__iter_src_by_ord_length; i++) {
        let traces__iter_src_by_ord__iter: any;
        traces__iter_src_by_ord__iter = {};
        traces__iter_src_by_ord__iter.proto_id = this.readUint32("little_endian");
        traces__iter_src_by_ord__iter.pc = this.readUint32("little_endian");
        traces__iter.src_by_ord.push(traces__iter_src_by_ord__iter);
      }
      traces__iter.deopt_mode = this.readUint8();
      traces__iter.inline_effects = this.readUint8();
      traces__iter.exit_snapshots = [];
      const traces__iter_exit_snapshots_length = this.readUint32("little_endian");
      for (let i = 0; i < traces__iter_exit_snapshots_length; i++) {
        let traces__iter_exit_snapshots__iter: any;
        traces__iter_exit_snapshots__iter = {};
        traces__iter_exit_snapshots__iter.resume_pc = this.readUint32("little_endian");
        traces__iter_exit_snapshots__iter.slots_begin = this.readUint32("little_endian");
        traces__iter_exit_snapshots__iter.slots_len = this.readUint32("little_endian");
        traces__iter_exit_snapshots__iter.register_count = this.readUint16("little_endian");
        traces__iter_exit_snapshots__iter.top = this.readUint16("little_endian");
        traces__iter_exit_snapshots__iter.frames_begin = this.readUint32("little_endian");
        traces__iter_exit_snapshots__iter.frames_len = this.readUint8();
        traces__iter_exit_snapshots__iter.flags = this.readUint8();
        traces__iter_exit_snapshots__iter.pops = this.readUint8();
        traces__iter.exit_snapshots.push(traces__iter_exit_snapshots__iter);
      }
      traces__iter.exit_snapshot_slots = [];
      const traces__iter_exit_snapshot_slots_length = this.readUint32("little_endian");
      for (let i = 0; i < traces__iter_exit_snapshot_slots_length; i++) {
        let traces__iter_exit_snapshot_slots__iter: any;
        traces__iter_exit_snapshot_slots__iter = {};
        traces__iter_exit_snapshot_slots__iter.slot = this.readUint16("little_endian");
        traces__iter_exit_snapshot_slots__iter.ref = this.readUint16("little_endian");
        traces__iter.exit_snapshot_slots.push(traces__iter_exit_snapshot_slots__iter);
      }
      traces__iter.exit_frames = [];
      const traces__iter_exit_frames_length = this.readUint32("little_endian");
      for (let i = 0; i < traces__iter_exit_frames_length; i++) {
        let traces__iter_exit_frames__iter: any;
        traces__iter_exit_frames__iter = {};
        traces__iter_exit_frames__iter.proto_id = this.readUint32("little_endian");
        traces__iter_exit_frames__iter.base_off = this.readUint32("little_endian");
        traces__iter_exit_frames__iter.caller_pc = this.readUint32("little_endian");
        traces__iter_exit_frames__iter.closure = this.readUint16("little_endian");
        traces__iter_exit_frames__iter.ret_dest = this.readUint16("little_endian");
        traces__iter_exit_frames__iter.ret_count = this.readUint16("little_endian");
        traces__iter_exit_frames__iter.protect = this.readUint8();
        traces__iter_exit_frames__iter.cont = this.readUint8();
        traces__iter_exit_frames__iter.phase = this.readUint8();
        traces__iter.exit_frames.push(traces__iter_exit_frames__iter);
      }
      traces__iter.exit_snap_by_ord = [];
      const traces__iter_exit_snap_by_ord_length = this.readUint32("little_endian");
      for (let i = 0; i < traces__iter_exit_snap_by_ord_length; i++) {
        let traces__iter_exit_snap_by_ord__iter: any;
        traces__iter_exit_snap_by_ord__iter = this.readUint32("little_endian");
        traces__iter.exit_snap_by_ord.push(traces__iter_exit_snap_by_ord__iter);
      }
      traces__iter.entry_pc = this.readUint32("little_endian");
      traces__iter.entry_frames = [];
      const traces__iter_entry_frames_length = this.readUint8();
      for (let i = 0; i < traces__iter_entry_frames_length; i++) {
        let traces__iter_entry_frames__iter: any;
        traces__iter_entry_frames__iter = {};
        traces__iter_entry_frames__iter.proto_id = this.readUint32("little_endian");
        traces__iter_entry_frames__iter.base_off = this.readUint32("little_endian");
        traces__iter_entry_frames__iter.caller_pc = this.readUint32("little_endian");
        traces__iter_entry_frames__iter.closure = this.readUint16("little_endian");
        traces__iter_entry_frames__iter.ret_dest = this.readUint16("little_endian");
        traces__iter_entry_frames__iter.ret_count = this.readUint16("little_endian");
        traces__iter_entry_frames__iter.protect = this.readUint8();
        traces__iter_entry_frames__iter.cont = this.readUint8();
        traces__iter_entry_frames__iter.phase = this.readUint8();
        traces__iter.entry_frames.push(traces__iter_entry_frames__iter);
      }
      traces__iter.glue_pops = [];
      const traces__iter_glue_pops_length = this.readUint8();
      for (let i = 0; i < traces__iter_glue_pops_length; i++) {
        let traces__iter_glue_pops__iter: any;
        traces__iter_glue_pops__iter = {};
        traces__iter_glue_pops__iter.parent_proto_id = this.readUint32("little_endian");
        traces__iter_glue_pops__iter.parent_resume_pc = this.readUint32("little_endian");
        traces__iter_glue_pops__iter.shift = this.readUint16("little_endian");
        traces__iter_glue_pops__iter.ret_dest = this.readUint16("little_endian");
        traces__iter_glue_pops__iter.ret_count = this.readUint16("little_endian");
        traces__iter.glue_pops.push(traces__iter_glue_pops__iter);
      }
      value.traces.push(traces__iter);
    }
    return value;
  }
}

/**
 * A reference to a heap object by its stable GcHeader.id (src/gc.zig). Every inter-object edge in a snapshot is one of these — never a pointer (an address would leak ASLR and break deterministic replay; docs/design/02-determinism.md).
 */
export interface HeapRefInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  id: number;
}

/**
 * A reference to a heap object by its stable GcHeader.id (src/gc.zig). Every inter-object edge in a snapshot is one of these — never a pointer (an address would leak ASLR and break deterministic replay; docs/design/02-determinism.md).
 */
export interface HeapRefOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  id: number;
}

export type HeapRef = HeapRefOutput;

export class HeapRefEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapRefInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.id, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapRef value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapRef): number {
    return 4; // id
  }
}

export class HeapRefDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapRefOutput {
    const value: any = {};

    value.id = this.readUint32("little_endian");
    return value;
  }
}

/**
 * A live runtime Value on the wire (src/value.zig). `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4) — the same ordinals as ConstValue. Unlike a trace ConstValue, a heap_ref here may reference ANY heap object (table/closure/string/...), carried as the referenced object's id (HeapRef).
 */
export interface SnapValueInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  tag: number;
  /**
   * Discriminated Union
   * Type that can be one of several variants, chosen based on a discriminator value. Supports peek-based (read ahead) or field-based (reference earlier field) discrimination.
   *
   * @remarks
   *
   * Discriminator: field 'tag'
   * Variants: 5
   * - ConstNil (when value === 0)
   * - ConstBool (when value === 1)
   * - ConstInt (when value === 2)
   * - ConstFloat (when value === 3)
   * - HeapRef (when value === 4)
   */
  body: { type: 'ConstNil'; value: ConstNilInput } | { type: 'ConstBool'; value: ConstBoolInput } | { type: 'ConstInt'; value: ConstIntInput } | { type: 'ConstFloat'; value: ConstFloatInput } | { type: 'HeapRef'; value: HeapRefInput };
}

/**
 * A live runtime Value on the wire (src/value.zig). `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4) — the same ordinals as ConstValue. Unlike a trace ConstValue, a heap_ref here may reference ANY heap object (table/closure/string/...), carried as the referenced object's id (HeapRef).
 */
export interface SnapValueOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  tag: number;
  /**
   * Discriminated Union
   * Type that can be one of several variants, chosen based on a discriminator value. Supports peek-based (read ahead) or field-based (reference earlier field) discrimination.
   *
   * @remarks
   *
   * Discriminator: field 'tag'
   * Variants: 5
   * - ConstNil (when value === 0)
   * - ConstBool (when value === 1)
   * - ConstInt (when value === 2)
   * - ConstFloat (when value === 3)
   * - HeapRef (when value === 4)
   */
  body: { type: 'ConstNil'; value: ConstNilOutput } | { type: 'ConstBool'; value: ConstBoolOutput } | { type: 'ConstInt'; value: ConstIntOutput } | { type: 'ConstFloat'; value: ConstFloatOutput } | { type: 'HeapRef'; value: HeapRefOutput };
}

export type SnapValue = SnapValueOutput;

/**
 * Variant tags for SnapValue.body
 */
export const enum SnapValueBodyVariant {
  ConstNil = 'ConstNil',
  ConstBool = 'ConstBool',
  ConstInt = 'ConstInt',
  ConstFloat = 'ConstFloat',
  HeapRef = 'HeapRef',
}

export class SnapValueEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: SnapValueInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.tag);
    if (value.body.type === 'ConstNil') {
      const encoder_value = new ConstNilEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstBool') {
      const encoder_value = new ConstBoolEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstInt') {
      const encoder_value = new ConstIntEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstFloat') {
      const encoder_value = new ConstFloatEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapRef') {
      const encoder_value = new HeapRefEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown variant type: ${(value.body as any).type}`);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a SnapValue value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: SnapValue): number {
    let size = 0;
    size += 1; // tag
    if (value.body.type === 'ConstNil') {
      const _enc = new ConstNilEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstBool') {
      const _enc = new ConstBoolEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstInt') {
      const _enc = new ConstIntEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstFloat') {
      const _enc = new ConstFloatEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapRef') {
      const _enc = new HeapRefEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown variant type for body: ${(value.body as any).type}`);
    }
    return size;
  }
}

export class SnapValueDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): SnapValueOutput {
    const value: any = {};

    value.tag = this.readUint8();
    if (value.tag === 0) {
      const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstNil', value: payload };
    }
    else if (value.tag === 1) {
      const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstBool', value: payload };
    }
    else if (value.tag === 2) {
      const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstInt', value: payload };
    }
    else if (value.tag === 3) {
      const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstFloat', value: payload };
    }
    else if (value.tag === 4) {
      const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapRef', value: payload };
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${value.tag}`);
    }
    return value;
  }
}

/**
 * A register tombstone (doc 61 Phase K): the slot was dead at capture, so its contents are not part of the program's state. Restore writes nil.
 */
export interface DeadSlotInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  pad: number;
}

/**
 * A register tombstone (doc 61 Phase K): the slot was dead at capture, so its contents are not part of the program's state. Restore writes nil.
 */
export interface DeadSlotOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  pad: number;
}

export type DeadSlot = DeadSlotOutput;

export class DeadSlotEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: DeadSlotInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.pad);
    return this.finish();
  }

  /**
   * Calculate the encoded size of a DeadSlot value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: DeadSlot): number {
    return 1; // pad
  }
}

export class DeadSlotDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): DeadSlotOutput {
    const value: any = {};

    value.pad = this.readUint8();
    return value;
  }
}

/**
 * One register in Keyframe.stack: a SnapValue (same tags and ordinals) or, at tag 255 (outside the Value.Tag space), a DeadSlot tombstone. Only the stack can hold a tombstone; heap edges are SnapValue.
 */
export interface StackValueInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  tag: number;
  /**
   * Discriminated Union
   * Type that can be one of several variants, chosen based on a discriminator value. Supports peek-based (read ahead) or field-based (reference earlier field) discrimination.
   *
   * @remarks
   *
   * Discriminator: field 'tag'
   * Variants: 6
   * - ConstNil (when value === 0)
   * - ConstBool (when value === 1)
   * - ConstInt (when value === 2)
   * - ConstFloat (when value === 3)
   * - HeapRef (when value === 4)
   * - DeadSlot (when value === 255)
   */
  body: { type: 'ConstNil'; value: ConstNilInput } | { type: 'ConstBool'; value: ConstBoolInput } | { type: 'ConstInt'; value: ConstIntInput } | { type: 'ConstFloat'; value: ConstFloatInput } | { type: 'HeapRef'; value: HeapRefInput } | { type: 'DeadSlot'; value: DeadSlotInput };
}

/**
 * One register in Keyframe.stack: a SnapValue (same tags and ordinals) or, at tag 255 (outside the Value.Tag space), a DeadSlot tombstone. Only the stack can hold a tombstone; heap edges are SnapValue.
 */
export interface StackValueOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  tag: number;
  /**
   * Discriminated Union
   * Type that can be one of several variants, chosen based on a discriminator value. Supports peek-based (read ahead) or field-based (reference earlier field) discrimination.
   *
   * @remarks
   *
   * Discriminator: field 'tag'
   * Variants: 6
   * - ConstNil (when value === 0)
   * - ConstBool (when value === 1)
   * - ConstInt (when value === 2)
   * - ConstFloat (when value === 3)
   * - HeapRef (when value === 4)
   * - DeadSlot (when value === 255)
   */
  body: { type: 'ConstNil'; value: ConstNilOutput } | { type: 'ConstBool'; value: ConstBoolOutput } | { type: 'ConstInt'; value: ConstIntOutput } | { type: 'ConstFloat'; value: ConstFloatOutput } | { type: 'HeapRef'; value: HeapRefOutput } | { type: 'DeadSlot'; value: DeadSlotOutput };
}

export type StackValue = StackValueOutput;

/**
 * Variant tags for StackValue.body
 */
export const enum StackValueBodyVariant {
  ConstNil = 'ConstNil',
  ConstBool = 'ConstBool',
  ConstInt = 'ConstInt',
  ConstFloat = 'ConstFloat',
  HeapRef = 'HeapRef',
  DeadSlot = 'DeadSlot',
}

export class StackValueEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: StackValueInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.tag);
    if (value.body.type === 'ConstNil') {
      const encoder_value = new ConstNilEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstBool') {
      const encoder_value = new ConstBoolEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstInt') {
      const encoder_value = new ConstIntEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstFloat') {
      const encoder_value = new ConstFloatEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapRef') {
      const encoder_value = new HeapRefEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'DeadSlot') {
      const encoder_value = new DeadSlotEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown variant type: ${(value.body as any).type}`);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a StackValue value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: StackValue): number {
    let size = 0;
    size += 1; // tag
    if (value.body.type === 'ConstNil') {
      const _enc = new ConstNilEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstBool') {
      const _enc = new ConstBoolEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstInt') {
      const _enc = new ConstIntEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstFloat') {
      const _enc = new ConstFloatEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapRef') {
      const _enc = new HeapRefEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'DeadSlot') {
      const _enc = new DeadSlotEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown variant type for body: ${(value.body as any).type}`);
    }
    return size;
  }
}

export class StackValueDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): StackValueOutput {
    const value: any = {};

    value.tag = this.readUint8();
    if (value.tag === 0) {
      const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstNil', value: payload };
    }
    else if (value.tag === 1) {
      const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstBool', value: payload };
    }
    else if (value.tag === 2) {
      const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstInt', value: payload };
    }
    else if (value.tag === 3) {
      const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstFloat', value: payload };
    }
    else if (value.tag === 4) {
      const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapRef', value: payload };
    }
    else if (value.tag === 255) {
      const decoder = new DeadSlotDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'DeadSlot', value: payload };
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${value.tag}`);
    }
    return value;
  }
}

/**
 * Hash binding in insertion order (v30). Nil val denotes a deleted next control valid until the next hash insertion; its key's heap ID is weak and need not resolve. Array entries are positional in HeapTable.array.
 */
export interface TableEntryInput {
  /**
   * A live runtime Value on the wire (src/value.zig). `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4) — the same ordinals as ConstValue. Unlike a trace ConstValue, a heap_ref here may reference ANY heap object (table/closure/string/...), carried as the referenced object's id (HeapRef).
   */
  key: SnapValueInput;
  /**
   * A live runtime Value on the wire (src/value.zig). `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4) — the same ordinals as ConstValue. Unlike a trace ConstValue, a heap_ref here may reference ANY heap object (table/closure/string/...), carried as the referenced object's id (HeapRef).
   */
  val: SnapValueInput;
}

/**
 * Hash binding in insertion order (v30). Nil val denotes a deleted next control valid until the next hash insertion; its key's heap ID is weak and need not resolve. Array entries are positional in HeapTable.array.
 */
export interface TableEntryOutput {
  /**
   * A live runtime Value on the wire (src/value.zig). `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4) — the same ordinals as ConstValue. Unlike a trace ConstValue, a heap_ref here may reference ANY heap object (table/closure/string/...), carried as the referenced object's id (HeapRef).
   */
  key: SnapValueOutput;
  /**
   * A live runtime Value on the wire (src/value.zig). `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4) — the same ordinals as ConstValue. Unlike a trace ConstValue, a heap_ref here may reference ANY heap object (table/closure/string/...), carried as the referenced object's id (HeapRef).
   */
  val: SnapValueOutput;
}

export type TableEntry = TableEntryOutput;

export class TableEntryEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: TableEntryInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    const encoder_key = new SnapValueEncoder();
    const encoded_key = encoder_key.encode(value.key);
    for (const byte of encoded_key) {
      this.writeUint8(byte);
    }
    const encoder_val = new SnapValueEncoder();
    const encoded_val = encoder_val.encode(value.val);
    for (const byte of encoded_val) {
      this.writeUint8(byte);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a TableEntry value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: TableEntry): number {
    let size = 0;
    // key: custom type (SnapValue)
    const key_encoder = new SnapValueEncoder();
    size += key_encoder.calculateSize(value.key);
    // val: custom type (SnapValue)
    const val_encoder = new SnapValueEncoder();
    size += val_encoder.calculateSize(value.val);
    return size;
  }
}

export class TableEntryDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): TableEntryOutput {
    const value: any = {};

    value.key = {};
    value.key.tag = this.readUint8();
    if (value.key.tag === 0) {
      const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), value.key);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.key.body = { type: 'ConstNil', value: payload };
    }
    else if (value.key.tag === 1) {
      const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), value.key);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.key.body = { type: 'ConstBool', value: payload };
    }
    else if (value.key.tag === 2) {
      const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), value.key);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.key.body = { type: 'ConstInt', value: payload };
    }
    else if (value.key.tag === 3) {
      const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), value.key);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.key.body = { type: 'ConstFloat', value: payload };
    }
    else if (value.key.tag === 4) {
      const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), value.key);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.key.body = { type: 'HeapRef', value: payload };
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${value.key.tag}`);
    }
    value.val = {};
    value.val.tag = this.readUint8();
    if (value.val.tag === 0) {
      const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), value.val);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.val.body = { type: 'ConstNil', value: payload };
    }
    else if (value.val.tag === 1) {
      const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), value.val);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.val.body = { type: 'ConstBool', value: payload };
    }
    else if (value.val.tag === 2) {
      const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), value.val);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.val.body = { type: 'ConstInt', value: payload };
    }
    else if (value.val.tag === 3) {
      const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), value.val);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.val.body = { type: 'ConstFloat', value: payload };
    }
    else if (value.val.tag === 4) {
      const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), value.val);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.val.body = { type: 'HeapRef', value: payload };
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${value.val.tag}`);
    }
    return value;
  }
}

/**
 * A heap string object's raw bytes (mahina strings are byte strings, not necessarily UTF-8). Interned at restore.
 */
export interface HeapStringInput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  bytes: number[];
}

/**
 * A heap string object's raw bytes (mahina strings are byte strings, not necessarily UTF-8). Interned at restore.
 */
export interface HeapStringOutput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  bytes: number[];
}

export type HeapString = HeapStringOutput;

export class HeapStringEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapStringInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.bytes.length, "little_endian");
    for (let value_bytes__iter_index = 0; value_bytes__iter_index < value.bytes.length; value_bytes__iter_index++) {
      const value_bytes__iter = value.bytes[value_bytes__iter_index];
      this.writeUint8(value_bytes__iter);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapString value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapString): number {
    let size = 0;
    // bytes: bytes (kind: length_prefixed)
    size += value.bytes.length;
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class HeapStringDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapStringOutput {
    const value: any = {};

    value.bytes = [];
    const bytes_length = this.readUint32("little_endian");
    for (let i = 0; i < bytes_length; i++) {
      let bytes__iter: any;
      bytes__iter = this.readUint8();
      value.bytes.push(bytes__iter);
    }
    return value;
  }
}

/**
 * A flattened grid array part (doc 14), carried as a grid (doc 61 Phase K) so restore rebuilds the same representation. `elem` is the cell lane (array.Lane ordinal, a fixed-width bitmap lane), `stride` the cells per row, `row_len[r]` row r's logical length, and `cells` the rows*stride cells row-major, nil for a hole.
 */
export interface GridPartInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  elem: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  stride: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  row_len: number[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  cells: SnapValueInput[];
}

/**
 * A flattened grid array part (doc 14), carried as a grid (doc 61 Phase K) so restore rebuilds the same representation. `elem` is the cell lane (array.Lane ordinal, a fixed-width bitmap lane), `stride` the cells per row, `row_len[r]` row r's logical length, and `cells` the rows*stride cells row-major, nil for a hole.
 */
export interface GridPartOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  elem: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  stride: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  row_len: number[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  cells: SnapValueOutput[];
}

export type GridPart = GridPartOutput;

export class GridPartEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: GridPartInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.elem);
    this.writeUint32(value.stride, "little_endian");
    this.writeUint32(value.row_len.length, "little_endian");
    for (let value_row_len__iter_index = 0; value_row_len__iter_index < value.row_len.length; value_row_len__iter_index++) {
      const value_row_len__iter = value.row_len[value_row_len__iter_index];
      this.writeUint32(value_row_len__iter, "little_endian");
    }
    this.writeUint32(value.cells.length, "little_endian");
    for (let value_cells__iter_index = 0; value_cells__iter_index < value.cells.length; value_cells__iter_index++) {
      const value_cells__iter = value.cells[value_cells__iter_index];
      const encoder_value_cells__iter = new SnapValueEncoder();
      const encoded_value_cells__iter = encoder_value_cells__iter.encode(value_cells__iter);
      for (const byte of encoded_value_cells__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a GridPart value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: GridPart): number {
    let size = 0;
    size += 5; // elem + stride
    // row_len: array (kind: length_prefixed)
    for (const item of value.row_len) {
      size += 4;
    }
    size += 4; // length prefix (uint32)
    // cells: array (kind: length_prefixed)
    for (const item of value.cells) {
      const cells_itemEncoder = new SnapValueEncoder();
      size += cells_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class GridPartDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): GridPartOutput {
    const value: any = {};

    value.elem = this.readUint8();
    value.stride = this.readUint32("little_endian");
    value.row_len = [];
    const row_len_length = this.readUint32("little_endian");
    for (let i = 0; i < row_len_length; i++) {
      let row_len__iter: any;
      row_len__iter = this.readUint32("little_endian");
      value.row_len.push(row_len__iter);
    }
    value.cells = [];
    const cells_length = this.readUint32("little_endian");
    for (let i = 0; i < cells_length; i++) {
      let cells__iter: any;
      cells__iter = {};
      cells__iter.tag = this.readUint8();
      if (cells__iter.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), cells__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        cells__iter.body = { type: 'ConstNil', value: payload };
      }
      else if (cells__iter.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), cells__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        cells__iter.body = { type: 'ConstBool', value: payload };
      }
      else if (cells__iter.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), cells__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        cells__iter.body = { type: 'ConstInt', value: payload };
      }
      else if (cells__iter.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), cells__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        cells__iter.body = { type: 'ConstFloat', value: payload };
      }
      else if (cells__iter.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), cells__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        cells__iter.body = { type: 'HeapRef', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${cells__iter.tag}`);
      }
      value.cells.push(cells__iter);
    }
    return value;
  }
}

/**
 * A table object: the dense array part (keys 0..asize-1, positionally — entry i IS logical key i, slot-0 hole included in-band; doc 18) plus the hash part (every other key; an array-covered integer key in the hash is invalid and rejected at restore). Edges are SnapValue heap_refs. metatable_id is the table's metatable as a 1-based optional id (header.id + 1), or 0 when it has none — id 0 IS a live object (the first allocation gets id 0), so a bare id cannot be the none sentinel. The array part's representation rides along (doc 61 Phase K), because it decides later grid inflation and so later allocations: `lane` is its array.Lane ordinal, `flags` bit 0 is `frozen` and bit 1 the table's `no_grid`; bit 2 is the table's `readonly` (frozen by table.freeze, doc 76 §5), which a restored table keeps. A grid (lane = grid) has an empty `array` and exactly one `grid` entry; any other lane has none. `rehash_threshold` is the hash population at which the next new integer key re-splits array and hash (Table.rehash). It depends on the table's history and decides where later keys land, which `#t` and `next` can observe, so it is carried rather than recomputed; it is always at least 4.
 */
export interface HeapTableInput {
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  array: SnapValueInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  entries: TableEntryInput[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  metatable_id: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  lane: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  flags: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  rehash_threshold: bigint;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  grid: GridPartInput[];
}

/**
 * A table object: the dense array part (keys 0..asize-1, positionally — entry i IS logical key i, slot-0 hole included in-band; doc 18) plus the hash part (every other key; an array-covered integer key in the hash is invalid and rejected at restore). Edges are SnapValue heap_refs. metatable_id is the table's metatable as a 1-based optional id (header.id + 1), or 0 when it has none — id 0 IS a live object (the first allocation gets id 0), so a bare id cannot be the none sentinel. The array part's representation rides along (doc 61 Phase K), because it decides later grid inflation and so later allocations: `lane` is its array.Lane ordinal, `flags` bit 0 is `frozen` and bit 1 the table's `no_grid`; bit 2 is the table's `readonly` (frozen by table.freeze, doc 76 §5), which a restored table keeps. A grid (lane = grid) has an empty `array` and exactly one `grid` entry; any other lane has none. `rehash_threshold` is the hash population at which the next new integer key re-splits array and hash (Table.rehash). It depends on the table's history and decides where later keys land, which `#t` and `next` can observe, so it is carried rather than recomputed; it is always at least 4.
 */
export interface HeapTableOutput {
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  array: SnapValueOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  entries: TableEntryOutput[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  metatable_id: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  lane: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  flags: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  rehash_threshold: bigint;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  grid: GridPartOutput[];
}

export type HeapTable = HeapTableOutput;

export class HeapTableEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapTableInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.array.length, "little_endian");
    for (let value_array__iter_index = 0; value_array__iter_index < value.array.length; value_array__iter_index++) {
      const value_array__iter = value.array[value_array__iter_index];
      const encoder_value_array__iter = new SnapValueEncoder();
      const encoded_value_array__iter = encoder_value_array__iter.encode(value_array__iter);
      for (const byte of encoded_value_array__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint32(value.entries.length, "little_endian");
    for (let value_entries__iter_index = 0; value_entries__iter_index < value.entries.length; value_entries__iter_index++) {
      const value_entries__iter = value.entries[value_entries__iter_index];
      const encoder_value_entries__iter = new TableEntryEncoder();
      const encoded_value_entries__iter = encoder_value_entries__iter.encode(value_entries__iter);
      for (const byte of encoded_value_entries__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint32(value.metatable_id, "little_endian");
    this.writeUint8(value.lane);
    this.writeUint8(value.flags);
    this.writeUint64(value.rehash_threshold, "little_endian");
    this.writeUint8(value.grid.length);
    for (let value_grid__iter_index = 0; value_grid__iter_index < value.grid.length; value_grid__iter_index++) {
      const value_grid__iter = value.grid[value_grid__iter_index];
      const encoder_value_grid__iter = new GridPartEncoder();
      const encoded_value_grid__iter = encoder_value_grid__iter.encode(value_grid__iter);
      for (const byte of encoded_value_grid__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapTable value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapTable): number {
    let size = 0;
    // array: array (kind: length_prefixed)
    for (const item of value.array) {
      const array_itemEncoder = new SnapValueEncoder();
      size += array_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    // entries: array (kind: length_prefixed)
    for (const item of value.entries) {
      const entries_itemEncoder = new TableEntryEncoder();
      size += entries_itemEncoder.calculateSize(item);
    }
    size += 18; // length prefix (uint32) + metatable_id + lane + flags + rehash_threshold
    // grid: array (kind: length_prefixed)
    for (const item of value.grid) {
      const grid_itemEncoder = new GridPartEncoder();
      size += grid_itemEncoder.calculateSize(item);
    }
    size += 1; // length prefix (uint8)
    return size;
  }
}

export class HeapTableDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapTableOutput {
    const value: any = {};

    value.array = [];
    const array_length = this.readUint32("little_endian");
    for (let i = 0; i < array_length; i++) {
      let array__iter: any;
      array__iter = {};
      array__iter.tag = this.readUint8();
      if (array__iter.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), array__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        array__iter.body = { type: 'ConstNil', value: payload };
      }
      else if (array__iter.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), array__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        array__iter.body = { type: 'ConstBool', value: payload };
      }
      else if (array__iter.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), array__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        array__iter.body = { type: 'ConstInt', value: payload };
      }
      else if (array__iter.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), array__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        array__iter.body = { type: 'ConstFloat', value: payload };
      }
      else if (array__iter.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), array__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        array__iter.body = { type: 'HeapRef', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${array__iter.tag}`);
      }
      value.array.push(array__iter);
    }
    value.entries = [];
    const entries_length = this.readUint32("little_endian");
    for (let i = 0; i < entries_length; i++) {
      let entries__iter: any;
      entries__iter = {};
      entries__iter.key = {};
      entries__iter.key.tag = this.readUint8();
      if (entries__iter.key.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), entries__iter.key);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        entries__iter.key.body = { type: 'ConstNil', value: payload };
      }
      else if (entries__iter.key.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), entries__iter.key);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        entries__iter.key.body = { type: 'ConstBool', value: payload };
      }
      else if (entries__iter.key.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), entries__iter.key);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        entries__iter.key.body = { type: 'ConstInt', value: payload };
      }
      else if (entries__iter.key.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), entries__iter.key);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        entries__iter.key.body = { type: 'ConstFloat', value: payload };
      }
      else if (entries__iter.key.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), entries__iter.key);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        entries__iter.key.body = { type: 'HeapRef', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${entries__iter.key.tag}`);
      }
      entries__iter.val = {};
      entries__iter.val.tag = this.readUint8();
      if (entries__iter.val.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), entries__iter.val);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        entries__iter.val.body = { type: 'ConstNil', value: payload };
      }
      else if (entries__iter.val.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), entries__iter.val);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        entries__iter.val.body = { type: 'ConstBool', value: payload };
      }
      else if (entries__iter.val.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), entries__iter.val);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        entries__iter.val.body = { type: 'ConstInt', value: payload };
      }
      else if (entries__iter.val.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), entries__iter.val);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        entries__iter.val.body = { type: 'ConstFloat', value: payload };
      }
      else if (entries__iter.val.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), entries__iter.val);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        entries__iter.val.body = { type: 'HeapRef', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${entries__iter.val.tag}`);
      }
      value.entries.push(entries__iter);
    }
    value.metatable_id = this.readUint32("little_endian");
    value.lane = this.readUint8();
    value.flags = this.readUint8();
    value.rehash_threshold = this.readUint64("little_endian");
    value.grid = [];
    const grid_length = this.readUint8();
    for (let i = 0; i < grid_length; i++) {
      let grid__iter: any;
      grid__iter = {};
      grid__iter.elem = this.readUint8();
      grid__iter.stride = this.readUint32("little_endian");
      grid__iter.row_len = [];
      const grid__iter_row_len_length = this.readUint32("little_endian");
      for (let i = 0; i < grid__iter_row_len_length; i++) {
        let grid__iter_row_len__iter: any;
        grid__iter_row_len__iter = this.readUint32("little_endian");
        grid__iter.row_len.push(grid__iter_row_len__iter);
      }
      grid__iter.cells = [];
      const grid__iter_cells_length = this.readUint32("little_endian");
      for (let i = 0; i < grid__iter_cells_length; i++) {
        let grid__iter_cells__iter: any;
        grid__iter_cells__iter = {};
        grid__iter_cells__iter.tag = this.readUint8();
        if (grid__iter_cells__iter.tag === 0) {
          const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), grid__iter_cells__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          grid__iter_cells__iter.body = { type: 'ConstNil', value: payload };
        }
        else if (grid__iter_cells__iter.tag === 1) {
          const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), grid__iter_cells__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          grid__iter_cells__iter.body = { type: 'ConstBool', value: payload };
        }
        else if (grid__iter_cells__iter.tag === 2) {
          const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), grid__iter_cells__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          grid__iter_cells__iter.body = { type: 'ConstInt', value: payload };
        }
        else if (grid__iter_cells__iter.tag === 3) {
          const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), grid__iter_cells__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          grid__iter_cells__iter.body = { type: 'ConstFloat', value: payload };
        }
        else if (grid__iter_cells__iter.tag === 4) {
          const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), grid__iter_cells__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          grid__iter_cells__iter.body = { type: 'HeapRef', value: payload };
        } else {
          throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${grid__iter_cells__iter.tag}`);
        }
        grid__iter.cells.push(grid__iter_cells__iter);
      }
      value.grid.push(grid__iter);
    }
    return value;
  }
}

/**
 * A closure: a stable proto id (rebound from the program image at restore, never serialized inline — same stance as a trace anchor) plus the ids of its captured upvalue cells.
 */
export interface HeapClosureInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  proto_id: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  upvalue_ids: number[];
}

/**
 * A closure: a stable proto id (rebound from the program image at restore, never serialized inline — same stance as a trace anchor) plus the ids of its captured upvalue cells.
 */
export interface HeapClosureOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  proto_id: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  upvalue_ids: number[];
}

export type HeapClosure = HeapClosureOutput;

export class HeapClosureEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapClosureInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.proto_id, "little_endian");
    this.writeUint16(value.upvalue_ids.length, "little_endian");
    for (let value_upvalue_ids__iter_index = 0; value_upvalue_ids__iter_index < value.upvalue_ids.length; value_upvalue_ids__iter_index++) {
      const value_upvalue_ids__iter = value.upvalue_ids[value_upvalue_ids__iter_index];
      this.writeUint32(value_upvalue_ids__iter, "little_endian");
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapClosure value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapClosure): number {
    let size = 0;
    size += 4; // proto_id
    // upvalue_ids: array (kind: length_prefixed)
    for (const item of value.upvalue_ids) {
      size += 4;
    }
    size += 2; // length prefix (uint16)
    return size;
  }
}

export class HeapClosureDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapClosureOutput {
    const value: any = {};

    value.proto_id = this.readUint32("little_endian");
    value.upvalue_ids = [];
    const upvalue_ids_length = this.readUint16("little_endian");
    for (let i = 0; i < upvalue_ids_length; i++) {
      let upvalue_ids__iter: any;
      upvalue_ids__iter = this.readUint32("little_endian");
      value.upvalue_ids.push(upvalue_ids__iter);
    }
    return value;
  }
}

/**
 * A captured-variable cell. closed=1: `value` is the held value. closed=0 (open): `value` is the CURRENT contents of the stack slot at capture; restore re-derives the live slot from the saved stack window + Keyframe.open_upvalues (F2b).
 */
export interface HeapUpvalueInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  closed: number;
  /**
   * A live runtime Value on the wire (src/value.zig). `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4) — the same ordinals as ConstValue. Unlike a trace ConstValue, a heap_ref here may reference ANY heap object (table/closure/string/...), carried as the referenced object's id (HeapRef).
   */
  value: SnapValueInput;
}

/**
 * A captured-variable cell. closed=1: `value` is the held value. closed=0 (open): `value` is the CURRENT contents of the stack slot at capture; restore re-derives the live slot from the saved stack window + Keyframe.open_upvalues (F2b).
 */
export interface HeapUpvalueOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  closed: number;
  /**
   * A live runtime Value on the wire (src/value.zig). `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4) — the same ordinals as ConstValue. Unlike a trace ConstValue, a heap_ref here may reference ANY heap object (table/closure/string/...), carried as the referenced object's id (HeapRef).
   */
  value: SnapValueOutput;
}

export type HeapUpvalue = HeapUpvalueOutput;

export class HeapUpvalueEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapUpvalueInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.closed);
    const encoder_value = new SnapValueEncoder();
    const encoded_value = encoder_value.encode(value.value);
    for (const byte of encoded_value) {
      this.writeUint8(byte);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapUpvalue value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapUpvalue): number {
    let size = 0;
    size += 1; // closed
    // value: custom type (SnapValue)
    const value_encoder = new SnapValueEncoder();
    size += value_encoder.calculateSize(value.value);
    return size;
  }
}

export class HeapUpvalueDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapUpvalueOutput {
    const value: any = {};

    value.closed = this.readUint8();
    value.value = {};
    value.value.tag = this.readUint8();
    if (value.value.tag === 0) {
      const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'ConstNil', value: payload };
    }
    else if (value.value.tag === 1) {
      const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'ConstBool', value: payload };
    }
    else if (value.value.tag === 2) {
      const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'ConstInt', value: payload };
    }
    else if (value.value.tag === 3) {
      const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'ConstFloat', value: payload };
    }
    else if (value.value.tag === 4) {
      const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'HeapRef', value: payload };
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${value.value.tag}`);
    }
    return value;
  }
}

/**
 * A native (host/builtin) function, identified by name. Rebound to the installed base library by name at restore (the function pointer is meaningless on disk), so the name is serialized, with the values bound to it (doc 73: Lua's C-closure upvalues, e.g. a coroutine.wrap function's coroutine), as many as its registry row binds.
 */
export interface HeapNativeInput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  name: number[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  bound: SnapValueInput[];
}

/**
 * A native (host/builtin) function, identified by name. Rebound to the installed base library by name at restore (the function pointer is meaningless on disk), so the name is serialized, with the values bound to it (doc 73: Lua's C-closure upvalues, e.g. a coroutine.wrap function's coroutine), as many as its registry row binds.
 */
export interface HeapNativeOutput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  name: number[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  bound: SnapValueOutput[];
}

export type HeapNative = HeapNativeOutput;

export class HeapNativeEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapNativeInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.name.length, "little_endian");
    for (let value_name__iter_index = 0; value_name__iter_index < value.name.length; value_name__iter_index++) {
      const value_name__iter = value.name[value_name__iter_index];
      this.writeUint8(value_name__iter);
    }
    this.writeUint8(value.bound.length);
    for (let value_bound__iter_index = 0; value_bound__iter_index < value.bound.length; value_bound__iter_index++) {
      const value_bound__iter = value.bound[value_bound__iter_index];
      const encoder_value_bound__iter = new SnapValueEncoder();
      const encoded_value_bound__iter = encoder_value_bound__iter.encode(value_bound__iter);
      for (const byte of encoded_value_bound__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapNative value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapNative): number {
    let size = 0;
    // name: bytes (kind: length_prefixed)
    size += value.name.length;
    size += 4; // length prefix (uint32)
    // bound: array (kind: length_prefixed)
    for (const item of value.bound) {
      const bound_itemEncoder = new SnapValueEncoder();
      size += bound_itemEncoder.calculateSize(item);
    }
    size += 1; // length prefix (uint8)
    return size;
  }
}

export class HeapNativeDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapNativeOutput {
    const value: any = {};

    value.name = [];
    const name_length = this.readUint32("little_endian");
    for (let i = 0; i < name_length; i++) {
      let name__iter: any;
      name__iter = this.readUint8();
      value.name.push(name__iter);
    }
    value.bound = [];
    const bound_length = this.readUint8();
    for (let i = 0; i < bound_length; i++) {
      let bound__iter: any;
      bound__iter = {};
      bound__iter.tag = this.readUint8();
      if (bound__iter.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), bound__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        bound__iter.body = { type: 'ConstNil', value: payload };
      }
      else if (bound__iter.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), bound__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        bound__iter.body = { type: 'ConstBool', value: payload };
      }
      else if (bound__iter.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), bound__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        bound__iter.body = { type: 'ConstInt', value: payload };
      }
      else if (bound__iter.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), bound__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        bound__iter.body = { type: 'ConstFloat', value: payload };
      }
      else if (bound__iter.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), bound__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        bound__iter.body = { type: 'HeapRef', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${bound__iter.tag}`);
      }
      value.bound.push(bound__iter);
    }
    return value;
  }
}

/**
 * A native an embedding host registered (`mh_register_fn`, doc 86 §9.6), identified by its registration, not its name: registering a name again replaces the global, and the old native lives on while anything holds it, so two natives can share a name. `registration` is the box's registration id (slot in the low 32 bits, generation in the high 32). `flags` are the registration's `MH_FN_*` flags (1 = pure, 2 = effect, 0 = neither). Restore resolves the registration through a resolver the debug session supplies; without one (a `.replay` file, the visualiser) a keyframe holding one fails with UnknownNative.
 */
export interface HeapHostNativeInput {
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  registration: bigint;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  flags: number;
}

/**
 * A native an embedding host registered (`mh_register_fn`, doc 86 §9.6), identified by its registration, not its name: registering a name again replaces the global, and the old native lives on while anything holds it, so two natives can share a name. `registration` is the box's registration id (slot in the low 32 bits, generation in the high 32). `flags` are the registration's `MH_FN_*` flags (1 = pure, 2 = effect, 0 = neither). Restore resolves the registration through a resolver the debug session supplies; without one (a `.replay` file, the visualiser) a keyframe holding one fails with UnknownNative.
 */
export interface HeapHostNativeOutput {
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  registration: bigint;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  flags: number;
}

export type HeapHostNative = HeapHostNativeOutput;

export class HeapHostNativeEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapHostNativeInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint64(value.registration, "little_endian");
    this.writeUint8(value.flags);
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapHostNative value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapHostNative): number {
    return 9; // registration + flags
  }
}

export class HeapHostNativeDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapHostNativeOutput {
    const value: any = {};

    value.registration = this.readUint64("little_endian");
    value.flags = this.readUint8();
    return value;
  }
}

/**
 * A file as the host saw it when the keyframe was captured (doc 65 Q7): its size and modification time (nanoseconds since the epoch), and the handle's byte position. A live resume reopens the file only if size and mtime still match, then seeks to the position.
 */
export interface FileFingerprintInput {
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  size: bigint;
  /**
   * 64-bit Signed Integer
   * Fixed-width 64-bit signed integer (-9223372036854775808 to 9223372036854775807). Respects endianness configuration.
   */
  mtime_ns: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  position: bigint;
}

/**
 * A file as the host saw it when the keyframe was captured (doc 65 Q7): its size and modification time (nanoseconds since the epoch), and the handle's byte position. A live resume reopens the file only if size and mtime still match, then seeks to the position.
 */
export interface FileFingerprintOutput {
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  size: bigint;
  /**
   * 64-bit Signed Integer
   * Fixed-width 64-bit signed integer (-9223372036854775808 to 9223372036854775807). Respects endianness configuration.
   */
  mtime_ns: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  position: bigint;
}

export type FileFingerprint = FileFingerprintOutput;

export class FileFingerprintEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: FileFingerprintInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint64(value.size, "little_endian");
    this.writeInt64(value.mtime_ns, "little_endian");
    this.writeUint64(value.position, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a FileFingerprint value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: FileFingerprint): number {
    return 24; // size + mtime_ns + position
  }
}

export class FileFingerprintDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): FileFingerprintOutput {
    const value: any = {};

    value.size = this.readUint64("little_endian");
    value.mtime_ns = this.readInt64("little_endian");
    value.position = this.readUint64("little_endian");
    return value;
  }
}

/**
 * A file handle (doc 65 §4.1). `file_id` is the VM-assigned handle number the host keys its OS file by (0-2 are the standard streams); `kind` is file.File.Kind (stdin=0, stdout=1, stderr=2, file=3, tmpfile=4); `mode` the packed open mode (file.packMode: kind in bits 0-1 — read=0, write=1, append=2 — update in bit 2, binary in bit 3); `closed` 0/1; `path` the name it was opened with (empty for a standard stream or temporary file). `fingerprint` has one entry for an open file captured live (host metadata, not program state: a replay needs none, and a capture made in replay carries only what a restore gave it), none otherwise.
 */
export interface HeapFileInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  file_id: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  kind: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  mode: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  closed: number;
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  path: number[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  fingerprint: FileFingerprintInput[];
}

/**
 * A file handle (doc 65 §4.1). `file_id` is the VM-assigned handle number the host keys its OS file by (0-2 are the standard streams); `kind` is file.File.Kind (stdin=0, stdout=1, stderr=2, file=3, tmpfile=4); `mode` the packed open mode (file.packMode: kind in bits 0-1 — read=0, write=1, append=2 — update in bit 2, binary in bit 3); `closed` 0/1; `path` the name it was opened with (empty for a standard stream or temporary file). `fingerprint` has one entry for an open file captured live (host metadata, not program state: a replay needs none, and a capture made in replay carries only what a restore gave it), none otherwise.
 */
export interface HeapFileOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  file_id: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  kind: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  mode: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  closed: number;
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  path: number[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  fingerprint: FileFingerprintOutput[];
}

export type HeapFile = HeapFileOutput;

export class HeapFileEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapFileInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.file_id, "little_endian");
    this.writeUint8(value.kind);
    this.writeUint8(value.mode);
    this.writeUint8(value.closed);
    this.writeUint32(value.path.length, "little_endian");
    for (let value_path__iter_index = 0; value_path__iter_index < value.path.length; value_path__iter_index++) {
      const value_path__iter = value.path[value_path__iter_index];
      this.writeUint8(value_path__iter);
    }
    this.writeUint8(value.fingerprint.length);
    for (let value_fingerprint__iter_index = 0; value_fingerprint__iter_index < value.fingerprint.length; value_fingerprint__iter_index++) {
      const value_fingerprint__iter = value.fingerprint[value_fingerprint__iter_index];
      const encoder_value_fingerprint__iter = new FileFingerprintEncoder();
      const encoded_value_fingerprint__iter = encoder_value_fingerprint__iter.encode(value_fingerprint__iter);
      for (const byte of encoded_value_fingerprint__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapFile value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapFile): number {
    let size = 0;
    size += 7; // file_id + kind + mode + closed
    // path: bytes (kind: length_prefixed)
    size += value.path.length;
    size += 4; // length prefix (uint32)
    // fingerprint: array (kind: length_prefixed)
    for (const item of value.fingerprint) {
      const fingerprint_itemEncoder = new FileFingerprintEncoder();
      size += fingerprint_itemEncoder.calculateSize(item);
    }
    size += 1; // length prefix (uint8)
    return size;
  }
}

export class HeapFileDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapFileOutput {
    const value: any = {};

    value.file_id = this.readUint32("little_endian");
    value.kind = this.readUint8();
    value.mode = this.readUint8();
    value.closed = this.readUint8();
    value.path = [];
    const path_length = this.readUint32("little_endian");
    for (let i = 0; i < path_length; i++) {
      let path__iter: any;
      path__iter = this.readUint8();
      value.path.push(path__iter);
    }
    value.fingerprint = [];
    const fingerprint_length = this.readUint8();
    for (let i = 0; i < fingerprint_length; i++) {
      let fingerprint__iter: any;
      fingerprint__iter = {};
      fingerprint__iter.size = this.readUint64("little_endian");
      fingerprint__iter.mtime_ns = this.readInt64("little_endian");
      fingerprint__iter.position = this.readUint64("little_endian");
      value.fingerprint.push(fingerprint__iter);
    }
    return value;
  }
}

/**
 * A byte buffer (doc 68 §7.4): what a native's activation has built so far, such as `string.gsub`'s output between two replacement calls. Only its used bytes; the capacity is not state.
 */
export interface HeapBytesInput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  bytes: number[];
}

/**
 * A byte buffer (doc 68 §7.4): what a native's activation has built so far, such as `string.gsub`'s output between two replacement calls. Only its used bytes; the capacity is not state.
 */
export interface HeapBytesOutput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  bytes: number[];
}

export type HeapBytes = HeapBytesOutput;

export class HeapBytesEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapBytesInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.bytes.length, "little_endian");
    for (let value_bytes__iter_index = 0; value_bytes__iter_index < value.bytes.length; value_bytes__iter_index++) {
      const value_bytes__iter = value.bytes[value_bytes__iter_index];
      this.writeUint8(value_bytes__iter);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapBytes value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapBytes): number {
    let size = 0;
    // bytes: bytes (kind: length_prefixed)
    size += value.bytes.length;
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class HeapBytesDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapBytesOutput {
    const value: any = {};

    value.bytes = [];
    const bytes_length = this.readUint32("little_endian");
    for (let i = 0; i < bytes_length; i++) {
      let bytes__iter: any;
      bytes__iter = this.readUint8();
      value.bytes.push(bytes__iter);
    }
    return value;
  }
}

/**
 * Doc 93 §7.2 (v33): an independent seeded PRNG userdata (`math.rng`). Carries its four Xoshiro256++ state words; restore rejects the illegal all-zero fixed point.
 */
export interface HeapRngInput {
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  s0: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  s1: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  s2: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  s3: bigint;
}

/**
 * Doc 93 §7.2 (v33): an independent seeded PRNG userdata (`math.rng`). Carries its four Xoshiro256++ state words; restore rejects the illegal all-zero fixed point.
 */
export interface HeapRngOutput {
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  s0: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  s1: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  s2: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  s3: bigint;
}

export type HeapRng = HeapRngOutput;

export class HeapRngEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapRngInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint64(value.s0, "little_endian");
    this.writeUint64(value.s1, "little_endian");
    this.writeUint64(value.s2, "little_endian");
    this.writeUint64(value.s3, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapRng value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapRng): number {
    return 32; // s0 + s1 + s2 + s3
  }
}

export class HeapRngDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapRngOutput {
    const value: any = {};

    value.s0 = this.readUint64("little_endian");
    value.s1 = this.readUint64("little_endian");
    value.s2 = this.readUint64("little_endian");
    value.s3 = this.readUint64("little_endian");
    return value;
  }
}

/**
 * A program-visible mutable fixed-length `bytes` object (doc 94, v34, obj_type = 12).
 */
export interface HeapByteBufferInput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  bytes: number[];
}

/**
 * A program-visible mutable fixed-length `bytes` object (doc 94, v34, obj_type = 12).
 */
export interface HeapByteBufferOutput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  bytes: number[];
}

export type HeapByteBuffer = HeapByteBufferOutput;

export class HeapByteBufferEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapByteBufferInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.bytes.length, "little_endian");
    for (let value_bytes__iter_index = 0; value_bytes__iter_index < value.bytes.length; value_bytes__iter_index++) {
      const value_bytes__iter = value.bytes[value_bytes__iter_index];
      this.writeUint8(value_bytes__iter);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapByteBuffer value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapByteBuffer): number {
    let size = 0;
    // bytes: bytes (kind: length_prefixed)
    size += value.bytes.length;
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class HeapByteBufferDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapByteBufferOutput {
    const value: any = {};

    value.bytes = [];
    const bytes_length = this.readUint32("little_endian");
    for (let i = 0; i < bytes_length; i++) {
      let bytes__iter: any;
      bytes__iter = this.readUint8();
      value.bytes.push(bytes__iter);
    }
    return value;
  }
}

/**
 * A streaming SHA-256 hasher object (doc 94, v34, obj_type = 13): 8 chaining state words, the buffered 0..63 tail bytes (never uninitialized padding), and total_len.
 */
export interface HeapSha256Input {
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  s: number[];
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  buf: number[];
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  total_len: bigint;
}

/**
 * A streaming SHA-256 hasher object (doc 94, v34, obj_type = 13): 8 chaining state words, the buffered 0..63 tail bytes (never uninitialized padding), and total_len.
 */
export interface HeapSha256Output {
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  s: number[];
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  buf: number[];
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  total_len: bigint;
}

export type HeapSha256 = HeapSha256Output;

export class HeapSha256Encoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapSha256Input): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.s.length);
    for (let value_s__iter_index = 0; value_s__iter_index < value.s.length; value_s__iter_index++) {
      const value_s__iter = value.s[value_s__iter_index];
      this.writeUint32(value_s__iter, "little_endian");
    }
    this.writeUint8(value.buf.length);
    for (let value_buf__iter_index = 0; value_buf__iter_index < value.buf.length; value_buf__iter_index++) {
      const value_buf__iter = value.buf[value_buf__iter_index];
      this.writeUint8(value_buf__iter);
    }
    this.writeUint64(value.total_len, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapSha256 value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapSha256): number {
    let size = 0;
    // s: array (kind: length_prefixed)
    for (const item of value.s) {
      size += 4;
    }
    size += 1; // length prefix (uint8)
    // buf: bytes (kind: length_prefixed)
    size += value.buf.length;
    size += 9; // length prefix (uint8) + total_len
    return size;
  }
}

export class HeapSha256Decoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapSha256Output {
    const value: any = {};

    value.s = [];
    const s_length = this.readUint8();
    for (let i = 0; i < s_length; i++) {
      let s__iter: any;
      s__iter = this.readUint32("little_endian");
      value.s.push(s__iter);
    }
    value.buf = [];
    const buf_length = this.readUint8();
    for (let i = 0; i < buf_length; i++) {
      let buf__iter: any;
      buf__iter = this.readUint8();
      value.buf.push(buf__iter);
    }
    value.total_len = this.readUint64("little_endian");
    return value;
  }
}

/**
 * A compiled regular expression (doc 96 §1.6; provisional wire tag 14). Stores only the interned pattern string id and packed flags byte (bit 0=i, bit 1=m, bit 2=s); restore recompiles the NFA deterministically and restores the identical GC pacing charge.
 */
export interface HeapRegexInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  pattern_id: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  flags: number;
}

/**
 * A compiled regular expression (doc 96 §1.6; provisional wire tag 14). Stores only the interned pattern string id and packed flags byte (bit 0=i, bit 1=m, bit 2=s); restore recompiles the NFA deterministically and restores the identical GC pacing charge.
 */
export interface HeapRegexOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  pattern_id: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  flags: number;
}

export type HeapRegex = HeapRegexOutput;

export class HeapRegexEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapRegexInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.pattern_id, "little_endian");
    this.writeUint8(value.flags);
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapRegex value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapRegex): number {
    return 5; // pattern_id + flags
  }
}

export class HeapRegexDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapRegexOutput {
    const value: any = {};

    value.pattern_id = this.readUint32("little_endian");
    value.flags = this.readUint8();
    return value;
  }
}

/**
 * A stack that isn't running (doc 73): its live register window (a slot dead at capture is a DeadSlot tombstone, by the same keep set the collector walks it with), its call frames, bottom first, and its open upvalues. Laid out exactly as Keyframe's stack/frames/open_upvalues, which describe the running stack.
 */
export interface ThreadContextInput {
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  stack: StackValueInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  frames: FrameRefInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  open_upvalues: OpenUpvalueRefInput[];
}

/**
 * A stack that isn't running (doc 73): its live register window (a slot dead at capture is a DeadSlot tombstone, by the same keep set the collector walks it with), its call frames, bottom first, and its open upvalues. Laid out exactly as Keyframe's stack/frames/open_upvalues, which describe the running stack.
 */
export interface ThreadContextOutput {
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  stack: StackValueOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  frames: FrameRefOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  open_upvalues: OpenUpvalueRefOutput[];
}

export type ThreadContext = ThreadContextOutput;

export class ThreadContextEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: ThreadContextInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.stack.length, "little_endian");
    for (let value_stack__iter_index = 0; value_stack__iter_index < value.stack.length; value_stack__iter_index++) {
      const value_stack__iter = value.stack[value_stack__iter_index];
      const encoder_value_stack__iter = new StackValueEncoder();
      const encoded_value_stack__iter = encoder_value_stack__iter.encode(value_stack__iter);
      for (const byte of encoded_value_stack__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint16(value.frames.length, "little_endian");
    for (let value_frames__iter_index = 0; value_frames__iter_index < value.frames.length; value_frames__iter_index++) {
      const value_frames__iter = value.frames[value_frames__iter_index];
      const encoder_value_frames__iter = new FrameRefEncoder();
      const encoded_value_frames__iter = encoder_value_frames__iter.encode(value_frames__iter);
      for (const byte of encoded_value_frames__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint16(value.open_upvalues.length, "little_endian");
    for (let value_open_upvalues__iter_index = 0; value_open_upvalues__iter_index < value.open_upvalues.length; value_open_upvalues__iter_index++) {
      const value_open_upvalues__iter = value.open_upvalues[value_open_upvalues__iter_index];
      const encoder_value_open_upvalues__iter = new OpenUpvalueRefEncoder();
      const encoded_value_open_upvalues__iter = encoder_value_open_upvalues__iter.encode(value_open_upvalues__iter);
      for (const byte of encoded_value_open_upvalues__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a ThreadContext value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: ThreadContext): number {
    let size = 0;
    // stack: array (kind: length_prefixed)
    for (const item of value.stack) {
      const stack_itemEncoder = new StackValueEncoder();
      size += stack_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    // frames: array (kind: length_prefixed)
    for (const item of value.frames) {
      const frames_itemEncoder = new FrameRefEncoder();
      size += frames_itemEncoder.calculateSize(item);
    }
    size += 2; // length prefix (uint16)
    // open_upvalues: array (kind: length_prefixed)
    for (const item of value.open_upvalues) {
      const open_upvalues_itemEncoder = new OpenUpvalueRefEncoder();
      size += open_upvalues_itemEncoder.calculateSize(item);
    }
    size += 2; // length prefix (uint16)
    return size;
  }
}

export class ThreadContextDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): ThreadContextOutput {
    const value: any = {};

    value.stack = [];
    const stack_length = this.readUint32("little_endian");
    for (let i = 0; i < stack_length; i++) {
      let stack__iter: any;
      stack__iter = {};
      stack__iter.tag = this.readUint8();
      if (stack__iter.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        stack__iter.body = { type: 'ConstNil', value: payload };
      }
      else if (stack__iter.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        stack__iter.body = { type: 'ConstBool', value: payload };
      }
      else if (stack__iter.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        stack__iter.body = { type: 'ConstInt', value: payload };
      }
      else if (stack__iter.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        stack__iter.body = { type: 'ConstFloat', value: payload };
      }
      else if (stack__iter.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        stack__iter.body = { type: 'HeapRef', value: payload };
      }
      else if (stack__iter.tag === 255) {
        const decoder = new DeadSlotDecoder(this.bytes.slice(this.byteOffset), stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        stack__iter.body = { type: 'DeadSlot', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${stack__iter.tag}`);
      }
      value.stack.push(stack__iter);
    }
    value.frames = [];
    const frames_length = this.readUint16("little_endian");
    for (let i = 0; i < frames_length; i++) {
      let frames__iter: any;
      frames__iter = {};
      frames__iter.closure_id = this.readUint32("little_endian");
      frames__iter.pc = this.readUint32("little_endian");
      frames__iter.base = this.readUint32("little_endian");
      frames__iter.ret_dest = this.readUint16("little_endian");
      frames__iter.ret_count = this.readUint16("little_endian");
      frames__iter.varargs_base = this.readUint32("little_endian");
      frames__iter.varargs_count = this.readUint32("little_endian");
      frames__iter.ctl = this.readUint8();
      frames__iter.visit_pc = this.readUint32("little_endian");
      value.frames.push(frames__iter);
    }
    value.open_upvalues = [];
    const open_upvalues_length = this.readUint16("little_endian");
    for (let i = 0; i < open_upvalues_length; i++) {
      let open_upvalues__iter: any;
      open_upvalues__iter = {};
      open_upvalues__iter.stack_index = this.readUint32("little_endian");
      open_upvalues__iter.upvalue_id = this.readUint32("little_endian");
      value.open_upvalues.push(open_upvalues__iter);
    }
    return value;
  }
}

/**
 * A coroutine, Lua's `thread` value (doc 73). `kind` 0 is a coroutine, 1 the main program's thread object (made by the first coroutine.running on it; no stack, its status derived). `status` is coroutine.Thread.Status (suspended=0, running=1, normal=2, dead=3). `body` is the function it runs. `resumer_id` is the coroutine that resumed it as a 1-based optional id (0 = the main stack or none). `death` holds the error that killed it, if any (0 or 1 entries). `ret_lo`/`ret_c` are where a running or normal coroutine's resume results land in its resumer's stack and how many the call wants, and `wrapped` is 1 when that call is of its coroutine.wrap function (results without resume's `true`, an error raised again at the call); `yield_lo`/`yield_c` where a coroutine suspended at a yield takes the next resume's values; each pair is 0 when it means nothing in the status. Only the running coroutine (Keyframe.current_id) and the normal ones on its resumer chain are captured with a resumer and resume wiring. `has_stack` is 1 while the coroutine owns a stack (until it dies); `context` holds that stack (1 entry) when it isn't the running one.
 */
export interface HeapThreadInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  kind: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  status: number;
  /**
   * A live runtime Value on the wire (src/value.zig). `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4) — the same ordinals as ConstValue. Unlike a trace ConstValue, a heap_ref here may reference ANY heap object (table/closure/string/...), carried as the referenced object's id (HeapRef).
   */
  body: SnapValueInput;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  resumer_id: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  death: SnapValueInput[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  ret_lo: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_c: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  wrapped: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  yield_lo: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  yield_c: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  has_stack: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  context: ThreadContextInput[];
}

/**
 * A coroutine, Lua's `thread` value (doc 73). `kind` 0 is a coroutine, 1 the main program's thread object (made by the first coroutine.running on it; no stack, its status derived). `status` is coroutine.Thread.Status (suspended=0, running=1, normal=2, dead=3). `body` is the function it runs. `resumer_id` is the coroutine that resumed it as a 1-based optional id (0 = the main stack or none). `death` holds the error that killed it, if any (0 or 1 entries). `ret_lo`/`ret_c` are where a running or normal coroutine's resume results land in its resumer's stack and how many the call wants, and `wrapped` is 1 when that call is of its coroutine.wrap function (results without resume's `true`, an error raised again at the call); `yield_lo`/`yield_c` where a coroutine suspended at a yield takes the next resume's values; each pair is 0 when it means nothing in the status. Only the running coroutine (Keyframe.current_id) and the normal ones on its resumer chain are captured with a resumer and resume wiring. `has_stack` is 1 while the coroutine owns a stack (until it dies); `context` holds that stack (1 entry) when it isn't the running one.
 */
export interface HeapThreadOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  kind: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  status: number;
  /**
   * A live runtime Value on the wire (src/value.zig). `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4) — the same ordinals as ConstValue. Unlike a trace ConstValue, a heap_ref here may reference ANY heap object (table/closure/string/...), carried as the referenced object's id (HeapRef).
   */
  body: SnapValueOutput;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  resumer_id: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  death: SnapValueOutput[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  ret_lo: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_c: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  wrapped: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  yield_lo: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  yield_c: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  has_stack: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  context: ThreadContextOutput[];
}

export type HeapThread = HeapThreadOutput;

export class HeapThreadEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapThreadInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.kind);
    this.writeUint8(value.status);
    const encoder_body = new SnapValueEncoder();
    const encoded_body = encoder_body.encode(value.body);
    for (const byte of encoded_body) {
      this.writeUint8(byte);
    }
    this.writeUint32(value.resumer_id, "little_endian");
    this.writeUint8(value.death.length);
    for (let value_death__iter_index = 0; value_death__iter_index < value.death.length; value_death__iter_index++) {
      const value_death__iter = value.death[value_death__iter_index];
      const encoder_value_death__iter = new SnapValueEncoder();
      const encoded_value_death__iter = encoder_value_death__iter.encode(value_death__iter);
      for (const byte of encoded_value_death__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint32(value.ret_lo, "little_endian");
    this.writeUint16(value.ret_c, "little_endian");
    this.writeUint8(value.wrapped);
    this.writeUint32(value.yield_lo, "little_endian");
    this.writeUint16(value.yield_c, "little_endian");
    this.writeUint8(value.has_stack);
    this.writeUint8(value.context.length);
    for (let value_context__iter_index = 0; value_context__iter_index < value.context.length; value_context__iter_index++) {
      const value_context__iter = value.context[value_context__iter_index];
      const encoder_value_context__iter = new ThreadContextEncoder();
      const encoded_value_context__iter = encoder_value_context__iter.encode(value_context__iter);
      for (const byte of encoded_value_context__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapThread value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapThread): number {
    let size = 0;
    size += 2; // kind + status
    // body: custom type (SnapValue)
    const body_encoder = new SnapValueEncoder();
    size += body_encoder.calculateSize(value.body);
    size += 4; // resumer_id
    // death: array (kind: length_prefixed)
    for (const item of value.death) {
      const death_itemEncoder = new SnapValueEncoder();
      size += death_itemEncoder.calculateSize(item);
    }
    size += 15; // length prefix (uint8) + ret_lo + ret_c + wrapped + yield_lo + yield_c + has_stack
    // context: array (kind: length_prefixed)
    for (const item of value.context) {
      const context_itemEncoder = new ThreadContextEncoder();
      size += context_itemEncoder.calculateSize(item);
    }
    size += 1; // length prefix (uint8)
    return size;
  }
}

export class HeapThreadDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapThreadOutput {
    const value: any = {};

    value.kind = this.readUint8();
    value.status = this.readUint8();
    value.body = {};
    value.body.tag = this.readUint8();
    if (value.body.tag === 0) {
      const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), value.body);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body.body = { type: 'ConstNil', value: payload };
    }
    else if (value.body.tag === 1) {
      const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), value.body);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body.body = { type: 'ConstBool', value: payload };
    }
    else if (value.body.tag === 2) {
      const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), value.body);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body.body = { type: 'ConstInt', value: payload };
    }
    else if (value.body.tag === 3) {
      const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), value.body);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body.body = { type: 'ConstFloat', value: payload };
    }
    else if (value.body.tag === 4) {
      const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), value.body);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body.body = { type: 'HeapRef', value: payload };
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${value.body.tag}`);
    }
    value.resumer_id = this.readUint32("little_endian");
    value.death = [];
    const death_length = this.readUint8();
    for (let i = 0; i < death_length; i++) {
      let death__iter: any;
      death__iter = {};
      death__iter.tag = this.readUint8();
      if (death__iter.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), death__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        death__iter.body = { type: 'ConstNil', value: payload };
      }
      else if (death__iter.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), death__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        death__iter.body = { type: 'ConstBool', value: payload };
      }
      else if (death__iter.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), death__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        death__iter.body = { type: 'ConstInt', value: payload };
      }
      else if (death__iter.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), death__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        death__iter.body = { type: 'ConstFloat', value: payload };
      }
      else if (death__iter.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), death__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        death__iter.body = { type: 'HeapRef', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${death__iter.tag}`);
      }
      value.death.push(death__iter);
    }
    value.ret_lo = this.readUint32("little_endian");
    value.ret_c = this.readUint16("little_endian");
    value.wrapped = this.readUint8();
    value.yield_lo = this.readUint32("little_endian");
    value.yield_c = this.readUint16("little_endian");
    value.has_stack = this.readUint8();
    value.context = [];
    const context_length = this.readUint8();
    for (let i = 0; i < context_length; i++) {
      let context__iter: any;
      context__iter = {};
      context__iter.stack = [];
      const context__iter_stack_length = this.readUint32("little_endian");
      for (let i = 0; i < context__iter_stack_length; i++) {
        let context__iter_stack__iter: any;
        context__iter_stack__iter = {};
        context__iter_stack__iter.tag = this.readUint8();
        if (context__iter_stack__iter.tag === 0) {
          const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          context__iter_stack__iter.body = { type: 'ConstNil', value: payload };
        }
        else if (context__iter_stack__iter.tag === 1) {
          const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          context__iter_stack__iter.body = { type: 'ConstBool', value: payload };
        }
        else if (context__iter_stack__iter.tag === 2) {
          const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          context__iter_stack__iter.body = { type: 'ConstInt', value: payload };
        }
        else if (context__iter_stack__iter.tag === 3) {
          const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          context__iter_stack__iter.body = { type: 'ConstFloat', value: payload };
        }
        else if (context__iter_stack__iter.tag === 4) {
          const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          context__iter_stack__iter.body = { type: 'HeapRef', value: payload };
        }
        else if (context__iter_stack__iter.tag === 255) {
          const decoder = new DeadSlotDecoder(this.bytes.slice(this.byteOffset), context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          context__iter_stack__iter.body = { type: 'DeadSlot', value: payload };
        } else {
          throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${context__iter_stack__iter.tag}`);
        }
        context__iter.stack.push(context__iter_stack__iter);
      }
      context__iter.frames = [];
      const context__iter_frames_length = this.readUint16("little_endian");
      for (let i = 0; i < context__iter_frames_length; i++) {
        let context__iter_frames__iter: any;
        context__iter_frames__iter = {};
        context__iter_frames__iter.closure_id = this.readUint32("little_endian");
        context__iter_frames__iter.pc = this.readUint32("little_endian");
        context__iter_frames__iter.base = this.readUint32("little_endian");
        context__iter_frames__iter.ret_dest = this.readUint16("little_endian");
        context__iter_frames__iter.ret_count = this.readUint16("little_endian");
        context__iter_frames__iter.varargs_base = this.readUint32("little_endian");
        context__iter_frames__iter.varargs_count = this.readUint32("little_endian");
        context__iter_frames__iter.ctl = this.readUint8();
        context__iter_frames__iter.visit_pc = this.readUint32("little_endian");
        context__iter.frames.push(context__iter_frames__iter);
      }
      context__iter.open_upvalues = [];
      const context__iter_open_upvalues_length = this.readUint16("little_endian");
      for (let i = 0; i < context__iter_open_upvalues_length; i++) {
        let context__iter_open_upvalues__iter: any;
        context__iter_open_upvalues__iter = {};
        context__iter_open_upvalues__iter.stack_index = this.readUint32("little_endian");
        context__iter_open_upvalues__iter.upvalue_id = this.readUint32("little_endian");
        context__iter.open_upvalues.push(context__iter_open_upvalues__iter);
      }
      value.context.push(context__iter);
    }
    return value;
  }
}

/**
 * One heap object in a snapshot, tagged by `obj_type` (mirrors object.ObjectType: string=0, table=1, function=2, native=3, upvalue=4, file=7, thread=8, bytebuf=9, rng=11, bytes=12, sha256=13; one value has no ObjectType of its own: 10 is a native an embedding host registered, HeapHostNative, whose ObjectType is native). `id` is the object's stable GcHeader.id and the key every HeapRef points at. typed_array(5)/host(6) have no variant yet — emitting one is a serializer bug (UnsupportedObject), not a silent drop.
 */
export interface HeapObjectInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  id: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  obj_type: number;
  /**
   * Discriminated Union
   * Type that can be one of several variants, chosen based on a discriminator value. Supports peek-based (read ahead) or field-based (reference earlier field) discrimination.
   *
   * @remarks
   *
   * Discriminator: field 'obj_type'
   * Variants: 13
   * - HeapString (when value === 0)
   * - HeapTable (when value === 1)
   * - HeapClosure (when value === 2)
   * - HeapNative (when value === 3)
   * - HeapUpvalue (when value === 4)
   * - HeapFile (when value === 7)
   * - HeapThread (when value === 8)
   * - HeapBytes (when value === 9)
   * - HeapHostNative (when value === 10)
   * - HeapRng (when value === 11)
   * - HeapByteBuffer (when value === 12)
   * - HeapSha256 (when value === 13)
   * - HeapRegex (when value === 14)
   */
  body: { type: 'HeapString'; value: HeapStringInput } | { type: 'HeapTable'; value: HeapTableInput } | { type: 'HeapClosure'; value: HeapClosureInput } | { type: 'HeapNative'; value: HeapNativeInput } | { type: 'HeapUpvalue'; value: HeapUpvalueInput } | { type: 'HeapFile'; value: HeapFileInput } | { type: 'HeapThread'; value: HeapThreadInput } | { type: 'HeapBytes'; value: HeapBytesInput } | { type: 'HeapHostNative'; value: HeapHostNativeInput } | { type: 'HeapRng'; value: HeapRngInput } | { type: 'HeapByteBuffer'; value: HeapByteBufferInput } | { type: 'HeapSha256'; value: HeapSha256Input } | { type: 'HeapRegex'; value: HeapRegexInput };
}

/**
 * One heap object in a snapshot, tagged by `obj_type` (mirrors object.ObjectType: string=0, table=1, function=2, native=3, upvalue=4, file=7, thread=8, bytebuf=9, rng=11, bytes=12, sha256=13; one value has no ObjectType of its own: 10 is a native an embedding host registered, HeapHostNative, whose ObjectType is native). `id` is the object's stable GcHeader.id and the key every HeapRef points at. typed_array(5)/host(6) have no variant yet — emitting one is a serializer bug (UnsupportedObject), not a silent drop.
 */
export interface HeapObjectOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  id: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  obj_type: number;
  /**
   * Discriminated Union
   * Type that can be one of several variants, chosen based on a discriminator value. Supports peek-based (read ahead) or field-based (reference earlier field) discrimination.
   *
   * @remarks
   *
   * Discriminator: field 'obj_type'
   * Variants: 13
   * - HeapString (when value === 0)
   * - HeapTable (when value === 1)
   * - HeapClosure (when value === 2)
   * - HeapNative (when value === 3)
   * - HeapUpvalue (when value === 4)
   * - HeapFile (when value === 7)
   * - HeapThread (when value === 8)
   * - HeapBytes (when value === 9)
   * - HeapHostNative (when value === 10)
   * - HeapRng (when value === 11)
   * - HeapByteBuffer (when value === 12)
   * - HeapSha256 (when value === 13)
   * - HeapRegex (when value === 14)
   */
  body: { type: 'HeapString'; value: HeapStringOutput } | { type: 'HeapTable'; value: HeapTableOutput } | { type: 'HeapClosure'; value: HeapClosureOutput } | { type: 'HeapNative'; value: HeapNativeOutput } | { type: 'HeapUpvalue'; value: HeapUpvalueOutput } | { type: 'HeapFile'; value: HeapFileOutput } | { type: 'HeapThread'; value: HeapThreadOutput } | { type: 'HeapBytes'; value: HeapBytesOutput } | { type: 'HeapHostNative'; value: HeapHostNativeOutput } | { type: 'HeapRng'; value: HeapRngOutput } | { type: 'HeapByteBuffer'; value: HeapByteBufferOutput } | { type: 'HeapSha256'; value: HeapSha256Output } | { type: 'HeapRegex'; value: HeapRegexOutput };
}

export type HeapObject = HeapObjectOutput;

/**
 * Variant tags for HeapObject.body
 */
export const enum HeapObjectBodyVariant {
  HeapString = 'HeapString',
  HeapTable = 'HeapTable',
  HeapClosure = 'HeapClosure',
  HeapNative = 'HeapNative',
  HeapUpvalue = 'HeapUpvalue',
  HeapFile = 'HeapFile',
  HeapThread = 'HeapThread',
  HeapBytes = 'HeapBytes',
  HeapHostNative = 'HeapHostNative',
  HeapRng = 'HeapRng',
  HeapByteBuffer = 'HeapByteBuffer',
  HeapSha256 = 'HeapSha256',
  HeapRegex = 'HeapRegex',
}

export class HeapObjectEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HeapObjectInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.id, "little_endian");
    this.writeUint8(value.obj_type);
    if (value.body.type === 'HeapString') {
      const encoder_value = new HeapStringEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapTable') {
      const encoder_value = new HeapTableEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapClosure') {
      const encoder_value = new HeapClosureEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapNative') {
      const encoder_value = new HeapNativeEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapUpvalue') {
      const encoder_value = new HeapUpvalueEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapFile') {
      const encoder_value = new HeapFileEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapThread') {
      const encoder_value = new HeapThreadEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapBytes') {
      const encoder_value = new HeapBytesEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapHostNative') {
      const encoder_value = new HeapHostNativeEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapRng') {
      const encoder_value = new HeapRngEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapByteBuffer') {
      const encoder_value = new HeapByteBufferEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapSha256') {
      const encoder_value = new HeapSha256Encoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HeapRegex') {
      const encoder_value = new HeapRegexEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown variant type: ${(value.body as any).type}`);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HeapObject value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HeapObject): number {
    let size = 0;
    size += 5; // id + obj_type
    if (value.body.type === 'HeapString') {
      const _enc = new HeapStringEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapTable') {
      const _enc = new HeapTableEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapClosure') {
      const _enc = new HeapClosureEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapNative') {
      const _enc = new HeapNativeEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapUpvalue') {
      const _enc = new HeapUpvalueEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapFile') {
      const _enc = new HeapFileEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapThread') {
      const _enc = new HeapThreadEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapBytes') {
      const _enc = new HeapBytesEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapHostNative') {
      const _enc = new HeapHostNativeEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapRng') {
      const _enc = new HeapRngEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapByteBuffer') {
      const _enc = new HeapByteBufferEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapSha256') {
      const _enc = new HeapSha256Encoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HeapRegex') {
      const _enc = new HeapRegexEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown variant type for body: ${(value.body as any).type}`);
    }
    return size;
  }
}

export class HeapObjectDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HeapObjectOutput {
    const value: any = {};

    value.id = this.readUint32("little_endian");
    value.obj_type = this.readUint8();
    if (value.obj_type === 0) {
      const decoder = new HeapStringDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapString', value: payload };
    }
    else if (value.obj_type === 1) {
      const decoder = new HeapTableDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapTable', value: payload };
    }
    else if (value.obj_type === 2) {
      const decoder = new HeapClosureDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapClosure', value: payload };
    }
    else if (value.obj_type === 3) {
      const decoder = new HeapNativeDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapNative', value: payload };
    }
    else if (value.obj_type === 4) {
      const decoder = new HeapUpvalueDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapUpvalue', value: payload };
    }
    else if (value.obj_type === 7) {
      const decoder = new HeapFileDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapFile', value: payload };
    }
    else if (value.obj_type === 8) {
      const decoder = new HeapThreadDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapThread', value: payload };
    }
    else if (value.obj_type === 9) {
      const decoder = new HeapBytesDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapBytes', value: payload };
    }
    else if (value.obj_type === 10) {
      const decoder = new HeapHostNativeDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapHostNative', value: payload };
    }
    else if (value.obj_type === 11) {
      const decoder = new HeapRngDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapRng', value: payload };
    }
    else if (value.obj_type === 12) {
      const decoder = new HeapByteBufferDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapByteBuffer', value: payload };
    }
    else if (value.obj_type === 13) {
      const decoder = new HeapSha256Decoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapSha256', value: payload };
    }
    else if (value.obj_type === 14) {
      const decoder = new HeapRegexDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HeapRegex', value: payload };
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${value.obj_type}`);
    }
    return value;
  }
}

/**
 * An open upvalue's binding: the absolute stack index its cell points at, and the cell's object id. Lets restore re-point the cell into the rebuilt stack window. F2a (final-state capture) emits none; load-bearing in F2b.
 */
export interface OpenUpvalueRefInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  stack_index: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  upvalue_id: number;
}

/**
 * An open upvalue's binding: the absolute stack index its cell points at, and the cell's object id. Lets restore re-point the cell into the rebuilt stack window. F2a (final-state capture) emits none; load-bearing in F2b.
 */
export interface OpenUpvalueRefOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  stack_index: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  upvalue_id: number;
}

export type OpenUpvalueRef = OpenUpvalueRefOutput;

export class OpenUpvalueRefEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: OpenUpvalueRefInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.stack_index, "little_endian");
    this.writeUint32(value.upvalue_id, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a OpenUpvalueRef value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: OpenUpvalueRef): number {
    return 8; // stack_index + upvalue_id
  }
}

export class OpenUpvalueRefDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): OpenUpvalueRefOutput {
    const value: any = {};

    value.stack_index = this.readUint32("little_endian");
    value.upvalue_id = this.readUint32("little_endian");
    return value;
  }
}

/**
 * One active call frame, with the execution cursor needed to RESUME it mid-execution (F2c): the executing closure's id, the resumable program counter, the register-window base on the shared stack, the return-wiring (where this frame's results land in its parent, and how many the parent wants), the live vararg cursor, and the frame's control byte (`interp.FrameCtl`: v11 sets only `protect`, the tag of a function a `pcall`/`xpcall` protects, doc 68 §5). Windows stack contiguously: frames[i+1].base == frames[i].base + frames[i].closure.proto.num_registers. A non-empty vararg range lies below its frame base inside the live stack prefix; an empty range is encoded as base/count zero. The bottom (main) frame leaves ret_dest/ret_count unused. `visit_pc` (v26, doc 86 §5.3) is the pc of the last prologue the frame ran while a debug session was attached, or 0xFFFFFFFF when there was none (a frame that has run no prologue, and every frame of a VM no session debugs): it decides where the next line visit begins, so a restored VM judges its first prologue as the original did.
 */
export interface FrameRefInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  closure_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  pc: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  base: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_dest: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_count: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  varargs_base: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  varargs_count: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  ctl: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  visit_pc: number;
}

/**
 * One active call frame, with the execution cursor needed to RESUME it mid-execution (F2c): the executing closure's id, the resumable program counter, the register-window base on the shared stack, the return-wiring (where this frame's results land in its parent, and how many the parent wants), the live vararg cursor, and the frame's control byte (`interp.FrameCtl`: v11 sets only `protect`, the tag of a function a `pcall`/`xpcall` protects, doc 68 §5). Windows stack contiguously: frames[i+1].base == frames[i].base + frames[i].closure.proto.num_registers. A non-empty vararg range lies below its frame base inside the live stack prefix; an empty range is encoded as base/count zero. The bottom (main) frame leaves ret_dest/ret_count unused. `visit_pc` (v26, doc 86 §5.3) is the pc of the last prologue the frame ran while a debug session was attached, or 0xFFFFFFFF when there was none (a frame that has run no prologue, and every frame of a VM no session debugs): it decides where the next line visit begins, so a restored VM judges its first prologue as the original did.
 */
export interface FrameRefOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  closure_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  pc: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  base: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_dest: number;
  /**
   * 16-bit Unsigned Integer
   * Fixed-width 16-bit unsigned integer (0-65535). Respects endianness configuration (big-endian or little-endian).
   */
  ret_count: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  varargs_base: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  varargs_count: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  ctl: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  visit_pc: number;
}

export type FrameRef = FrameRefOutput;

export class FrameRefEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: FrameRefInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.closure_id, "little_endian");
    this.writeUint32(value.pc, "little_endian");
    this.writeUint32(value.base, "little_endian");
    this.writeUint16(value.ret_dest, "little_endian");
    this.writeUint16(value.ret_count, "little_endian");
    this.writeUint32(value.varargs_base, "little_endian");
    this.writeUint32(value.varargs_count, "little_endian");
    this.writeUint8(value.ctl);
    this.writeUint32(value.visit_pc, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a FrameRef value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: FrameRef): number {
    return 29; // closure_id + pc + base + ret_dest + ret_count + varargs_base + varargs_count + ctl + visit_pc
  }
}

export class FrameRefDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): FrameRefOutput {
    const value: any = {};

    value.closure_id = this.readUint32("little_endian");
    value.pc = this.readUint32("little_endian");
    value.base = this.readUint32("little_endian");
    value.ret_dest = this.readUint16("little_endian");
    value.ret_count = this.readUint16("little_endian");
    value.varargs_base = this.readUint32("little_endian");
    value.varargs_count = this.readUint32("little_endian");
    value.ctl = this.readUint8();
    value.visit_pc = this.readUint32("little_endian");
    return value;
  }
}

/**
 * Doc 92 §5.5: one direct dependency edge in a PackageMap owner (short name from [dependencies] → target owner id).
 */
export interface PkgDepEdgeInput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  key: number[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  owner: number;
}

/**
 * Doc 92 §5.5: one direct dependency edge in a PackageMap owner (short name from [dependencies] → target owner id).
 */
export interface PkgDepEdgeOutput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  key: number[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  owner: number;
}

export type PkgDepEdge = PkgDepEdgeOutput;

export class PkgDepEdgeEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: PkgDepEdgeInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.key.length, "little_endian");
    for (let value_key__iter_index = 0; value_key__iter_index < value.key.length; value_key__iter_index++) {
      const value_key__iter = value.key[value_key__iter_index];
      this.writeUint8(value_key__iter);
    }
    this.writeUint32(value.owner, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a PkgDepEdge value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: PkgDepEdge): number {
    let size = 0;
    // key: bytes (kind: length_prefixed)
    size += value.key.length;
    size += 8; // length prefix (uint32) + owner
    return size;
  }
}

export class PkgDepEdgeDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): PkgDepEdgeOutput {
    const value: any = {};

    value.key = [];
    const key_length = this.readUint32("little_endian");
    for (let i = 0; i < key_length; i++) {
      let key__iter: any;
      key__iter = this.readUint8();
      value.key.push(key__iter);
    }
    value.owner = this.readUint32("little_endian");
    return value;
  }
}

/**
 * Doc 92 §5.5: one owner in a PackageMap (kind: 0=project, 1=registry, 2=path; key_prefix for package.loaded keys, shown_prefix for diagnostics/tracebacks, and direct dependencies).
 */
export interface PkgOwnerInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  kind: number;
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  key_prefix: number[];
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  shown_prefix: number[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  deps: PkgDepEdgeInput[];
}

/**
 * Doc 92 §5.5: one owner in a PackageMap (kind: 0=project, 1=registry, 2=path; key_prefix for package.loaded keys, shown_prefix for diagnostics/tracebacks, and direct dependencies).
 */
export interface PkgOwnerOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  kind: number;
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  key_prefix: number[];
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  shown_prefix: number[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  deps: PkgDepEdgeOutput[];
}

export type PkgOwner = PkgOwnerOutput;

export class PkgOwnerEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: PkgOwnerInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.kind);
    this.writeUint32(value.key_prefix.length, "little_endian");
    for (let value_key_prefix__iter_index = 0; value_key_prefix__iter_index < value.key_prefix.length; value_key_prefix__iter_index++) {
      const value_key_prefix__iter = value.key_prefix[value_key_prefix__iter_index];
      this.writeUint8(value_key_prefix__iter);
    }
    this.writeUint32(value.shown_prefix.length, "little_endian");
    for (let value_shown_prefix__iter_index = 0; value_shown_prefix__iter_index < value.shown_prefix.length; value_shown_prefix__iter_index++) {
      const value_shown_prefix__iter = value.shown_prefix[value_shown_prefix__iter_index];
      this.writeUint8(value_shown_prefix__iter);
    }
    this.writeUint32(value.deps.length, "little_endian");
    for (let value_deps__iter_index = 0; value_deps__iter_index < value.deps.length; value_deps__iter_index++) {
      const value_deps__iter = value.deps[value_deps__iter_index];
      const encoder_value_deps__iter = new PkgDepEdgeEncoder();
      const encoded_value_deps__iter = encoder_value_deps__iter.encode(value_deps__iter);
      for (const byte of encoded_value_deps__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a PkgOwner value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: PkgOwner): number {
    let size = 0;
    size += 1; // kind
    // key_prefix: bytes (kind: length_prefixed)
    size += value.key_prefix.length;
    size += 4; // length prefix (uint32)
    // shown_prefix: bytes (kind: length_prefixed)
    size += value.shown_prefix.length;
    size += 4; // length prefix (uint32)
    // deps: array (kind: length_prefixed)
    for (const item of value.deps) {
      const deps_itemEncoder = new PkgDepEdgeEncoder();
      size += deps_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class PkgOwnerDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): PkgOwnerOutput {
    const value: any = {};

    value.kind = this.readUint8();
    value.key_prefix = [];
    const key_prefix_length = this.readUint32("little_endian");
    for (let i = 0; i < key_prefix_length; i++) {
      let key_prefix__iter: any;
      key_prefix__iter = this.readUint8();
      value.key_prefix.push(key_prefix__iter);
    }
    value.shown_prefix = [];
    const shown_prefix_length = this.readUint32("little_endian");
    for (let i = 0; i < shown_prefix_length; i++) {
      let shown_prefix__iter: any;
      shown_prefix__iter = this.readUint8();
      value.shown_prefix.push(shown_prefix__iter);
    }
    value.deps = [];
    const deps_length = this.readUint32("little_endian");
    for (let i = 0; i < deps_length; i++) {
      let deps__iter: any;
      deps__iter = {};
      deps__iter.key = [];
      const deps__iter_key_length = this.readUint32("little_endian");
      for (let i = 0; i < deps__iter_key_length; i++) {
        let deps__iter_key__iter: any;
        deps__iter_key__iter = this.readUint8();
        deps__iter.key.push(deps__iter_key__iter);
      }
      deps__iter.owner = this.readUint32("little_endian");
      value.deps.push(deps__iter);
    }
    return value;
  }
}

/**
 * Doc 92 §5.5: the VM's immutable package graph, carried in both EffectFile and Keyframe so replay resolves require() without reading mahina.toml, mahina-packages.lock, or the packages folder.
 */
export interface PkgMapInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  has_project_root: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  owners: PkgOwnerInput[];
}

/**
 * Doc 92 §5.5: the VM's immutable package graph, carried in both EffectFile and Keyframe so replay resolves require() without reading mahina.toml, mahina-packages.lock, or the packages folder.
 */
export interface PkgMapOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  has_project_root: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  owners: PkgOwnerOutput[];
}

export type PkgMap = PkgMapOutput;

export class PkgMapEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: PkgMapInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.has_project_root);
    this.writeUint32(value.owners.length, "little_endian");
    for (let value_owners__iter_index = 0; value_owners__iter_index < value.owners.length; value_owners__iter_index++) {
      const value_owners__iter = value.owners[value_owners__iter_index];
      const encoder_value_owners__iter = new PkgOwnerEncoder();
      const encoded_value_owners__iter = encoder_value_owners__iter.encode(value_owners__iter);
      for (const byte of encoded_value_owners__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a PkgMap value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: PkgMap): number {
    let size = 0;
    size += 1; // has_project_root
    // owners: array (kind: length_prefixed)
    for (const item of value.owners) {
      const owners_itemEncoder = new PkgOwnerEncoder();
      size += owners_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class PkgMapDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): PkgMapOutput {
    const value: any = {};

    value.has_project_root = this.readUint8();
    value.owners = [];
    const owners_length = this.readUint32("little_endian");
    for (let i = 0; i < owners_length; i++) {
      let owners__iter: any;
      owners__iter = {};
      owners__iter.kind = this.readUint8();
      owners__iter.key_prefix = [];
      const owners__iter_key_prefix_length = this.readUint32("little_endian");
      for (let i = 0; i < owners__iter_key_prefix_length; i++) {
        let owners__iter_key_prefix__iter: any;
        owners__iter_key_prefix__iter = this.readUint8();
        owners__iter.key_prefix.push(owners__iter_key_prefix__iter);
      }
      owners__iter.shown_prefix = [];
      const owners__iter_shown_prefix_length = this.readUint32("little_endian");
      for (let i = 0; i < owners__iter_shown_prefix_length; i++) {
        let owners__iter_shown_prefix__iter: any;
        owners__iter_shown_prefix__iter = this.readUint8();
        owners__iter.shown_prefix.push(owners__iter_shown_prefix__iter);
      }
      owners__iter.deps = [];
      const owners__iter_deps_length = this.readUint32("little_endian");
      for (let i = 0; i < owners__iter_deps_length; i++) {
        let owners__iter_deps__iter: any;
        owners__iter_deps__iter = {};
        owners__iter_deps__iter.key = [];
        const owners__iter_deps__iter_key_length = this.readUint32("little_endian");
        for (let i = 0; i < owners__iter_deps__iter_key_length; i++) {
          let owners__iter_deps__iter_key__iter: any;
          owners__iter_deps__iter_key__iter = this.readUint8();
          owners__iter_deps__iter.key.push(owners__iter_deps__iter_key__iter);
        }
        owners__iter_deps__iter.owner = this.readUint32("little_endian");
        owners__iter.deps.push(owners__iter_deps__iter);
      }
      value.owners.push(owners__iter);
    }
    return value;
  }
}

/**
 * Doc 92 §5.3/§5.5: one remembered (owner, name) -> package.loaded key resolution for a package or dependency module, carried in Keyframe so a resumed run skips repeat disk probes identically to the original run.
 */
export interface PkgResolvedEntryInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  owner: number;
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  name: number[];
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  key: number[];
}

/**
 * Doc 92 §5.3/§5.5: one remembered (owner, name) -> package.loaded key resolution for a package or dependency module, carried in Keyframe so a resumed run skips repeat disk probes identically to the original run.
 */
export interface PkgResolvedEntryOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  owner: number;
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  name: number[];
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  key: number[];
}

export type PkgResolvedEntry = PkgResolvedEntryOutput;

export class PkgResolvedEntryEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: PkgResolvedEntryInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.owner, "little_endian");
    this.writeUint32(value.name.length, "little_endian");
    for (let value_name__iter_index = 0; value_name__iter_index < value.name.length; value_name__iter_index++) {
      const value_name__iter = value.name[value_name__iter_index];
      this.writeUint8(value_name__iter);
    }
    this.writeUint32(value.key.length, "little_endian");
    for (let value_key__iter_index = 0; value_key__iter_index < value.key.length; value_key__iter_index++) {
      const value_key__iter = value.key[value_key__iter_index];
      this.writeUint8(value_key__iter);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a PkgResolvedEntry value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: PkgResolvedEntry): number {
    let size = 0;
    size += 4; // owner
    // name: bytes (kind: length_prefixed)
    size += value.name.length;
    size += 4; // length prefix (uint32)
    // key: bytes (kind: length_prefixed)
    size += value.key.length;
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class PkgResolvedEntryDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): PkgResolvedEntryOutput {
    const value: any = {};

    value.owner = this.readUint32("little_endian");
    value.name = [];
    const name_length = this.readUint32("little_endian");
    for (let i = 0; i < name_length; i++) {
      let name__iter: any;
      name__iter = this.readUint8();
      value.name.push(name__iter);
    }
    value.key = [];
    const key_length = this.readUint32("little_endian");
    for (let i = 0; i < key_length; i++) {
      let key__iter: any;
      key__iter = this.readUint8();
      value.key.push(key__iter);
    }
    return value;
  }
}

/**
 * One runtime-`load`ed chunk's recompile inputs (L-2, doc 92 §5.5): its source text, the chunk name it was loaded under, and its package owner id (`Proto.owner`, 0 = project). Restore range-checks `owner` against `Keyframe.pkg_map`, re-parses + re-compiles `source` (compile is deterministic) with `.owner = owner`, and renames the root proto to `name`.
 */
export interface LoadedChunkInput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  source: number[];
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  name: number[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  owner: number;
}

/**
 * One runtime-`load`ed chunk's recompile inputs (L-2, doc 92 §5.5): its source text, the chunk name it was loaded under, and its package owner id (`Proto.owner`, 0 = project). Restore range-checks `owner` against `Keyframe.pkg_map`, re-parses + re-compiles `source` (compile is deterministic) with `.owner = owner`, and renames the root proto to `name`.
 */
export interface LoadedChunkOutput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  source: number[];
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  name: number[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  owner: number;
}

export type LoadedChunk = LoadedChunkOutput;

export class LoadedChunkEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: LoadedChunkInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.source.length, "little_endian");
    for (let value_source__iter_index = 0; value_source__iter_index < value.source.length; value_source__iter_index++) {
      const value_source__iter = value.source[value_source__iter_index];
      this.writeUint8(value_source__iter);
    }
    this.writeUint32(value.name.length, "little_endian");
    for (let value_name__iter_index = 0; value_name__iter_index < value.name.length; value_name__iter_index++) {
      const value_name__iter = value.name[value_name__iter_index];
      this.writeUint8(value_name__iter);
    }
    this.writeUint32(value.owner, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a LoadedChunk value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: LoadedChunk): number {
    let size = 0;
    // source: bytes (kind: length_prefixed)
    size += value.source.length;
    size += 4; // length prefix (uint32)
    // name: bytes (kind: length_prefixed)
    size += value.name.length;
    size += 8; // length prefix (uint32) + owner
    return size;
  }
}

export class LoadedChunkDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): LoadedChunkOutput {
    const value: any = {};

    value.source = [];
    const source_length = this.readUint32("little_endian");
    for (let i = 0; i < source_length; i++) {
      let source__iter: any;
      source__iter = this.readUint8();
      value.source.push(source__iter);
    }
    value.name = [];
    const name_length = this.readUint32("little_endian");
    for (let i = 0; i < name_length; i++) {
      let name__iter: any;
      name__iter = this.readUint8();
      value.name.push(name__iter);
    }
    value.owner = this.readUint32("little_endian");
    return value;
  }
}

/**
 * A whole-VM state snapshot at one moment (docs/design/04-snapshot-replay-schema.md). The heap is a flat array of EVERY unswept object, in ascending id order (doc 61 Phase K: garbage included, so a restored VM gets the same intern hits and collection points); roots are the globals table id, the shared string-metatable id (1-based optional id: header.id + 1, or 0 = none), the file metatable and the default input and output handles (doc 65; the same 1-based optional ids), the live register window (a slot dead at capture is a DeadSlot tombstone), the active frame closures, and the open upvalues. `gc_target` is the heap's collection target in pacing units (one per object, plus doc 73's charge for every coroutine stack held); restore derives the live-object threshold from it and the restored stacks' charge. F2a captures the final state (empty stack/frames/open_upvalues); F2b adds mid-execution capture. `next_file_id` is the next file handle id to hand out (doc 65 §4.1), a deterministic counter like `next_obj_id`. `next_obj_id` is the heap's monotonic allocation counter (the next `GcHeader.id` to hand out): serialized so restore reproduces the id timeline EXACTLY even when objects were allocated and swept before the cut (a swept object bumped the counter but leaves no entry in `objects`, so reconstructing the counter as max(id)+1 would drift it low and diverge subsequent ids — which are observable via table/pairs ordering). `loaded_chunks` (L-2) carries every runtime-`load`ed chunk's source + name in load order: restore RE-COMPILES each (compile is deterministic) to regenerate identical protos/ids, so a live `load` closure survives snapshot→restore without serializing bytecode. Doc 73: `stack`/`frames`/`open_upvalues` are the RUNNING stack's; `current_id` names the coroutine running it as a 1-based optional id (0 = the main program), and then `main_context` (one entry) holds the main stack, stopped at the resume that started the chain. Doc 73 §7: `task_lib_id` is the task library's function table (1-based optional id; 0 = the program never used async code); its chunk is one of `loaded_chunks`. Doc 73 §7.6: `aio_ops_id` is the table of `aio` operations in flight, by operation id (1-based optional id; 0 = none started yet), and `aio_next_id` the next operation id, a deterministic counter like `next_file_id`. Doc 86 §6.1 (v22): `vm_state` is the VM state outside the heap that feeds observable behaviour; (v23) `host_roots` the values an embedding host holds. Doc 86 §9.6 (v28): `host_entry` holds one HostEntry when the capture was taken inside the outermost entry of an embedding host (a call into the guest that began with the VM idle), and is empty otherwise.
 */
export interface KeyframeInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  globals_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  string_metatable_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  file_metatable_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  rng_metatable_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  bytes_metatable_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  sha256_metatable_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  regex_metatable_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  io_input_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  io_output_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  next_file_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  next_obj_id: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  gc_target: bigint;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  objects: HeapObjectInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  stack: StackValueInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  frames: FrameRefInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  open_upvalues: OpenUpvalueRefInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  loaded_chunks: LoadedChunkInput[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  current_id: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  main_context: ThreadContextInput[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  task_lib_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  aio_ops_id: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  aio_next_id: bigint;
  /**
   * Doc 86 §6.1 (v22): the VM state outside the heap that feeds observable behaviour, so a restored VM resumes exactly. `rng` is the PRNG's Xoshiro256 state (empty before the first `random()` seeds it, else its four words); `safepoint_seq` the step the capture stopped at, whose prologue already ran (a resume does not count it again); `committed_effect_seq` the effects committed so far; `effect_cursor` the position in the session's effect log (in record mode the log's length; the log keeps its own encoded size); `warn_enabled`, `io_errors` (0 = raise, 1 = lua) and the two once-per-session pins (`io_errors_pinned`, `unicode_version_pinned`, 0/1) as their VM fields; `system_groups` the installed interface groups as `system.Groups`' bits; `exit_status` (v24) the code `os.exit` ended the run with, which a host reads after the run and may snapshot first (0 when it never ran); `clock_last_ns` (v25) the last clock value the program got, in nanoseconds since its zero, so a restored VM that records continues the clock from there.
   */
  vm_state: VmStateInput;
  /**
   * Doc 86 §6.1 (v23): the values an embedding host holds across the C boundary, which root objects as the guest's references do: `refs` is the `mh_ref` table by slot, `free` its free slots in reuse order (the last is reused first), and `parked` the C-boundary park (doc 59 §3.3), inline slots first. A heap value is carried as its object's id, so a restored VM roots the same objects and collects what the original did.
   */
  host_roots: HostRootsInput;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  host_entry: HostEntryInput[];
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  next_display_number: bigint;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  display_numbers: DisplayNumberInput[];
  /**
   * Doc 92 §5.5: the VM's immutable package graph, carried in both EffectFile and Keyframe so replay resolves require() without reading mahina.toml, mahina-packages.lock, or the packages folder.
   */
  pkg_map: PkgMapInput;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  pkg_resolved: PkgResolvedEntryInput[];
}

/**
 * A whole-VM state snapshot at one moment (docs/design/04-snapshot-replay-schema.md). The heap is a flat array of EVERY unswept object, in ascending id order (doc 61 Phase K: garbage included, so a restored VM gets the same intern hits and collection points); roots are the globals table id, the shared string-metatable id (1-based optional id: header.id + 1, or 0 = none), the file metatable and the default input and output handles (doc 65; the same 1-based optional ids), the live register window (a slot dead at capture is a DeadSlot tombstone), the active frame closures, and the open upvalues. `gc_target` is the heap's collection target in pacing units (one per object, plus doc 73's charge for every coroutine stack held); restore derives the live-object threshold from it and the restored stacks' charge. F2a captures the final state (empty stack/frames/open_upvalues); F2b adds mid-execution capture. `next_file_id` is the next file handle id to hand out (doc 65 §4.1), a deterministic counter like `next_obj_id`. `next_obj_id` is the heap's monotonic allocation counter (the next `GcHeader.id` to hand out): serialized so restore reproduces the id timeline EXACTLY even when objects were allocated and swept before the cut (a swept object bumped the counter but leaves no entry in `objects`, so reconstructing the counter as max(id)+1 would drift it low and diverge subsequent ids — which are observable via table/pairs ordering). `loaded_chunks` (L-2) carries every runtime-`load`ed chunk's source + name in load order: restore RE-COMPILES each (compile is deterministic) to regenerate identical protos/ids, so a live `load` closure survives snapshot→restore without serializing bytecode. Doc 73: `stack`/`frames`/`open_upvalues` are the RUNNING stack's; `current_id` names the coroutine running it as a 1-based optional id (0 = the main program), and then `main_context` (one entry) holds the main stack, stopped at the resume that started the chain. Doc 73 §7: `task_lib_id` is the task library's function table (1-based optional id; 0 = the program never used async code); its chunk is one of `loaded_chunks`. Doc 73 §7.6: `aio_ops_id` is the table of `aio` operations in flight, by operation id (1-based optional id; 0 = none started yet), and `aio_next_id` the next operation id, a deterministic counter like `next_file_id`. Doc 86 §6.1 (v22): `vm_state` is the VM state outside the heap that feeds observable behaviour; (v23) `host_roots` the values an embedding host holds. Doc 86 §9.6 (v28): `host_entry` holds one HostEntry when the capture was taken inside the outermost entry of an embedding host (a call into the guest that began with the VM idle), and is empty otherwise.
 */
export interface KeyframeOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  globals_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  string_metatable_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  file_metatable_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  rng_metatable_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  bytes_metatable_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  sha256_metatable_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  regex_metatable_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  io_input_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  io_output_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  next_file_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  next_obj_id: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  gc_target: bigint;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  objects: HeapObjectOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  stack: StackValueOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  frames: FrameRefOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint16
   */
  open_upvalues: OpenUpvalueRefOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  loaded_chunks: LoadedChunkOutput[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  current_id: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  main_context: ThreadContextOutput[];
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  task_lib_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  aio_ops_id: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  aio_next_id: bigint;
  /**
   * Doc 86 §6.1 (v22): the VM state outside the heap that feeds observable behaviour, so a restored VM resumes exactly. `rng` is the PRNG's Xoshiro256 state (empty before the first `random()` seeds it, else its four words); `safepoint_seq` the step the capture stopped at, whose prologue already ran (a resume does not count it again); `committed_effect_seq` the effects committed so far; `effect_cursor` the position in the session's effect log (in record mode the log's length; the log keeps its own encoded size); `warn_enabled`, `io_errors` (0 = raise, 1 = lua) and the two once-per-session pins (`io_errors_pinned`, `unicode_version_pinned`, 0/1) as their VM fields; `system_groups` the installed interface groups as `system.Groups`' bits; `exit_status` (v24) the code `os.exit` ended the run with, which a host reads after the run and may snapshot first (0 when it never ran); `clock_last_ns` (v25) the last clock value the program got, in nanoseconds since its zero, so a restored VM that records continues the clock from there.
   */
  vm_state: VmStateOutput;
  /**
   * Doc 86 §6.1 (v23): the values an embedding host holds across the C boundary, which root objects as the guest's references do: `refs` is the `mh_ref` table by slot, `free` its free slots in reuse order (the last is reused first), and `parked` the C-boundary park (doc 59 §3.3), inline slots first. A heap value is carried as its object's id, so a restored VM roots the same objects and collects what the original did.
   */
  host_roots: HostRootsOutput;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  host_entry: HostEntryOutput[];
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  next_display_number: bigint;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  display_numbers: DisplayNumberOutput[];
  /**
   * Doc 92 §5.5: the VM's immutable package graph, carried in both EffectFile and Keyframe so replay resolves require() without reading mahina.toml, mahina-packages.lock, or the packages folder.
   */
  pkg_map: PkgMapOutput;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  pkg_resolved: PkgResolvedEntryOutput[];
}

export type Keyframe = KeyframeOutput;

export class KeyframeEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: KeyframeInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.globals_id, "little_endian");
    this.writeUint32(value.string_metatable_id, "little_endian");
    this.writeUint32(value.file_metatable_id, "little_endian");
    this.writeUint32(value.rng_metatable_id, "little_endian");
    this.writeUint32(value.bytes_metatable_id, "little_endian");
    this.writeUint32(value.sha256_metatable_id, "little_endian");
    this.writeUint32(value.regex_metatable_id, "little_endian");
    this.writeUint32(value.io_input_id, "little_endian");
    this.writeUint32(value.io_output_id, "little_endian");
    this.writeUint32(value.next_file_id, "little_endian");
    this.writeUint32(value.next_obj_id, "little_endian");
    this.writeUint64(value.gc_target, "little_endian");
    this.writeUint32(value.objects.length, "little_endian");
    for (let value_objects__iter_index = 0; value_objects__iter_index < value.objects.length; value_objects__iter_index++) {
      const value_objects__iter = value.objects[value_objects__iter_index];
      const encoder_value_objects__iter = new HeapObjectEncoder();
      const encoded_value_objects__iter = encoder_value_objects__iter.encode(value_objects__iter);
      for (const byte of encoded_value_objects__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint32(value.stack.length, "little_endian");
    for (let value_stack__iter_index = 0; value_stack__iter_index < value.stack.length; value_stack__iter_index++) {
      const value_stack__iter = value.stack[value_stack__iter_index];
      const encoder_value_stack__iter = new StackValueEncoder();
      const encoded_value_stack__iter = encoder_value_stack__iter.encode(value_stack__iter);
      for (const byte of encoded_value_stack__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint16(value.frames.length, "little_endian");
    for (let value_frames__iter_index = 0; value_frames__iter_index < value.frames.length; value_frames__iter_index++) {
      const value_frames__iter = value.frames[value_frames__iter_index];
      const encoder_value_frames__iter = new FrameRefEncoder();
      const encoded_value_frames__iter = encoder_value_frames__iter.encode(value_frames__iter);
      for (const byte of encoded_value_frames__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint16(value.open_upvalues.length, "little_endian");
    for (let value_open_upvalues__iter_index = 0; value_open_upvalues__iter_index < value.open_upvalues.length; value_open_upvalues__iter_index++) {
      const value_open_upvalues__iter = value.open_upvalues[value_open_upvalues__iter_index];
      const encoder_value_open_upvalues__iter = new OpenUpvalueRefEncoder();
      const encoded_value_open_upvalues__iter = encoder_value_open_upvalues__iter.encode(value_open_upvalues__iter);
      for (const byte of encoded_value_open_upvalues__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint32(value.loaded_chunks.length, "little_endian");
    for (let value_loaded_chunks__iter_index = 0; value_loaded_chunks__iter_index < value.loaded_chunks.length; value_loaded_chunks__iter_index++) {
      const value_loaded_chunks__iter = value.loaded_chunks[value_loaded_chunks__iter_index];
      const encoder_value_loaded_chunks__iter = new LoadedChunkEncoder();
      const encoded_value_loaded_chunks__iter = encoder_value_loaded_chunks__iter.encode(value_loaded_chunks__iter);
      for (const byte of encoded_value_loaded_chunks__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint32(value.current_id, "little_endian");
    this.writeUint8(value.main_context.length);
    for (let value_main_context__iter_index = 0; value_main_context__iter_index < value.main_context.length; value_main_context__iter_index++) {
      const value_main_context__iter = value.main_context[value_main_context__iter_index];
      const encoder_value_main_context__iter = new ThreadContextEncoder();
      const encoded_value_main_context__iter = encoder_value_main_context__iter.encode(value_main_context__iter);
      for (const byte of encoded_value_main_context__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint32(value.task_lib_id, "little_endian");
    this.writeUint32(value.aio_ops_id, "little_endian");
    this.writeUint64(value.aio_next_id, "little_endian");
    const encoder_vm_state = new VmStateEncoder();
    const encoded_vm_state = encoder_vm_state.encode(value.vm_state);
    for (const byte of encoded_vm_state) {
      this.writeUint8(byte);
    }
    const encoder_host_roots = new HostRootsEncoder();
    const encoded_host_roots = encoder_host_roots.encode(value.host_roots);
    for (const byte of encoded_host_roots) {
      this.writeUint8(byte);
    }
    this.writeUint8(value.host_entry.length);
    for (let value_host_entry__iter_index = 0; value_host_entry__iter_index < value.host_entry.length; value_host_entry__iter_index++) {
      const value_host_entry__iter = value.host_entry[value_host_entry__iter_index];
      const encoder_value_host_entry__iter = new HostEntryEncoder();
      const encoded_value_host_entry__iter = encoder_value_host_entry__iter.encode(value_host_entry__iter);
      for (const byte of encoded_value_host_entry__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint64(value.next_display_number, "little_endian");
    this.writeUint32(value.display_numbers.length, "little_endian");
    for (let value_display_numbers__iter_index = 0; value_display_numbers__iter_index < value.display_numbers.length; value_display_numbers__iter_index++) {
      const value_display_numbers__iter = value.display_numbers[value_display_numbers__iter_index];
      const encoder_value_display_numbers__iter = new DisplayNumberEncoder();
      const encoded_value_display_numbers__iter = encoder_value_display_numbers__iter.encode(value_display_numbers__iter);
      for (const byte of encoded_value_display_numbers__iter) {
        this.writeUint8(byte);
      }
    }
    const encoder_pkg_map = new PkgMapEncoder();
    const encoded_pkg_map = encoder_pkg_map.encode(value.pkg_map);
    for (const byte of encoded_pkg_map) {
      this.writeUint8(byte);
    }
    this.writeUint32(value.pkg_resolved.length, "little_endian");
    for (let value_pkg_resolved__iter_index = 0; value_pkg_resolved__iter_index < value.pkg_resolved.length; value_pkg_resolved__iter_index++) {
      const value_pkg_resolved__iter = value.pkg_resolved[value_pkg_resolved__iter_index];
      const encoder_value_pkg_resolved__iter = new PkgResolvedEntryEncoder();
      const encoded_value_pkg_resolved__iter = encoder_value_pkg_resolved__iter.encode(value_pkg_resolved__iter);
      for (const byte of encoded_value_pkg_resolved__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a Keyframe value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: Keyframe): number {
    let size = 0;
    size += 52; // globals_id + string_metatable_id + file_metatable_id + rng_metatable_id + bytes_metatable_id + sha256_metatable_id + regex_metatable_id + io_input_id + io_output_id + next_file_id + next_obj_id + gc_target
    // objects: array (kind: length_prefixed)
    for (const item of value.objects) {
      const objects_itemEncoder = new HeapObjectEncoder();
      size += objects_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    // stack: array (kind: length_prefixed)
    for (const item of value.stack) {
      const stack_itemEncoder = new StackValueEncoder();
      size += stack_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    // frames: array (kind: length_prefixed)
    for (const item of value.frames) {
      const frames_itemEncoder = new FrameRefEncoder();
      size += frames_itemEncoder.calculateSize(item);
    }
    size += 2; // length prefix (uint16)
    // open_upvalues: array (kind: length_prefixed)
    for (const item of value.open_upvalues) {
      const open_upvalues_itemEncoder = new OpenUpvalueRefEncoder();
      size += open_upvalues_itemEncoder.calculateSize(item);
    }
    size += 2; // length prefix (uint16)
    // loaded_chunks: array (kind: length_prefixed)
    for (const item of value.loaded_chunks) {
      const loaded_chunks_itemEncoder = new LoadedChunkEncoder();
      size += loaded_chunks_itemEncoder.calculateSize(item);
    }
    size += 8; // length prefix (uint32) + current_id
    // main_context: array (kind: length_prefixed)
    for (const item of value.main_context) {
      const main_context_itemEncoder = new ThreadContextEncoder();
      size += main_context_itemEncoder.calculateSize(item);
    }
    size += 17; // length prefix (uint8) + task_lib_id + aio_ops_id + aio_next_id
    // vm_state: custom type (VmState)
    const vm_state_encoder = new VmStateEncoder();
    size += vm_state_encoder.calculateSize(value.vm_state);
    // host_roots: custom type (HostRoots)
    const host_roots_encoder = new HostRootsEncoder();
    size += host_roots_encoder.calculateSize(value.host_roots);
    // host_entry: array (kind: length_prefixed)
    for (const item of value.host_entry) {
      const host_entry_itemEncoder = new HostEntryEncoder();
      size += host_entry_itemEncoder.calculateSize(item);
    }
    size += 9; // length prefix (uint8) + next_display_number
    // display_numbers: array (kind: length_prefixed)
    for (const item of value.display_numbers) {
      const display_numbers_itemEncoder = new DisplayNumberEncoder();
      size += display_numbers_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    // pkg_map: custom type (PkgMap)
    const pkg_map_encoder = new PkgMapEncoder();
    size += pkg_map_encoder.calculateSize(value.pkg_map);
    // pkg_resolved: array (kind: length_prefixed)
    for (const item of value.pkg_resolved) {
      const pkg_resolved_itemEncoder = new PkgResolvedEntryEncoder();
      size += pkg_resolved_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class KeyframeDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): KeyframeOutput {
    const value: any = {};

    value.globals_id = this.readUint32("little_endian");
    value.string_metatable_id = this.readUint32("little_endian");
    value.file_metatable_id = this.readUint32("little_endian");
    value.rng_metatable_id = this.readUint32("little_endian");
    value.bytes_metatable_id = this.readUint32("little_endian");
    value.sha256_metatable_id = this.readUint32("little_endian");
    value.regex_metatable_id = this.readUint32("little_endian");
    value.io_input_id = this.readUint32("little_endian");
    value.io_output_id = this.readUint32("little_endian");
    value.next_file_id = this.readUint32("little_endian");
    value.next_obj_id = this.readUint32("little_endian");
    value.gc_target = this.readUint64("little_endian");
    value.objects = [];
    const objects_length = this.readUint32("little_endian");
    for (let i = 0; i < objects_length; i++) {
      let objects__iter: any;
      objects__iter = {};
      objects__iter.id = this.readUint32("little_endian");
      objects__iter.obj_type = this.readUint8();
      if (objects__iter.obj_type === 0) {
        const decoder = new HeapStringDecoder(this.bytes.slice(this.byteOffset), objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        objects__iter.body = { type: 'HeapString', value: payload };
      }
      else if (objects__iter.obj_type === 1) {
        const decoder = new HeapTableDecoder(this.bytes.slice(this.byteOffset), objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        objects__iter.body = { type: 'HeapTable', value: payload };
      }
      else if (objects__iter.obj_type === 2) {
        const decoder = new HeapClosureDecoder(this.bytes.slice(this.byteOffset), objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        objects__iter.body = { type: 'HeapClosure', value: payload };
      }
      else if (objects__iter.obj_type === 3) {
        const decoder = new HeapNativeDecoder(this.bytes.slice(this.byteOffset), objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        objects__iter.body = { type: 'HeapNative', value: payload };
      }
      else if (objects__iter.obj_type === 4) {
        const decoder = new HeapUpvalueDecoder(this.bytes.slice(this.byteOffset), objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        objects__iter.body = { type: 'HeapUpvalue', value: payload };
      }
      else if (objects__iter.obj_type === 7) {
        const decoder = new HeapFileDecoder(this.bytes.slice(this.byteOffset), objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        objects__iter.body = { type: 'HeapFile', value: payload };
      }
      else if (objects__iter.obj_type === 8) {
        const decoder = new HeapThreadDecoder(this.bytes.slice(this.byteOffset), objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        objects__iter.body = { type: 'HeapThread', value: payload };
      }
      else if (objects__iter.obj_type === 9) {
        const decoder = new HeapBytesDecoder(this.bytes.slice(this.byteOffset), objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        objects__iter.body = { type: 'HeapBytes', value: payload };
      }
      else if (objects__iter.obj_type === 10) {
        const decoder = new HeapHostNativeDecoder(this.bytes.slice(this.byteOffset), objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        objects__iter.body = { type: 'HeapHostNative', value: payload };
      }
      else if (objects__iter.obj_type === 11) {
        const decoder = new HeapRngDecoder(this.bytes.slice(this.byteOffset), objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        objects__iter.body = { type: 'HeapRng', value: payload };
      }
      else if (objects__iter.obj_type === 12) {
        const decoder = new HeapByteBufferDecoder(this.bytes.slice(this.byteOffset), objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        objects__iter.body = { type: 'HeapByteBuffer', value: payload };
      }
      else if (objects__iter.obj_type === 13) {
        const decoder = new HeapSha256Decoder(this.bytes.slice(this.byteOffset), objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        objects__iter.body = { type: 'HeapSha256', value: payload };
      }
      else if (objects__iter.obj_type === 14) {
        const decoder = new HeapRegexDecoder(this.bytes.slice(this.byteOffset), objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        objects__iter.body = { type: 'HeapRegex', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${objects__iter.obj_type}`);
      }
      value.objects.push(objects__iter);
    }
    value.stack = [];
    const stack_length = this.readUint32("little_endian");
    for (let i = 0; i < stack_length; i++) {
      let stack__iter: any;
      stack__iter = {};
      stack__iter.tag = this.readUint8();
      if (stack__iter.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        stack__iter.body = { type: 'ConstNil', value: payload };
      }
      else if (stack__iter.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        stack__iter.body = { type: 'ConstBool', value: payload };
      }
      else if (stack__iter.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        stack__iter.body = { type: 'ConstInt', value: payload };
      }
      else if (stack__iter.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        stack__iter.body = { type: 'ConstFloat', value: payload };
      }
      else if (stack__iter.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        stack__iter.body = { type: 'HeapRef', value: payload };
      }
      else if (stack__iter.tag === 255) {
        const decoder = new DeadSlotDecoder(this.bytes.slice(this.byteOffset), stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        stack__iter.body = { type: 'DeadSlot', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${stack__iter.tag}`);
      }
      value.stack.push(stack__iter);
    }
    value.frames = [];
    const frames_length = this.readUint16("little_endian");
    for (let i = 0; i < frames_length; i++) {
      let frames__iter: any;
      frames__iter = {};
      frames__iter.closure_id = this.readUint32("little_endian");
      frames__iter.pc = this.readUint32("little_endian");
      frames__iter.base = this.readUint32("little_endian");
      frames__iter.ret_dest = this.readUint16("little_endian");
      frames__iter.ret_count = this.readUint16("little_endian");
      frames__iter.varargs_base = this.readUint32("little_endian");
      frames__iter.varargs_count = this.readUint32("little_endian");
      frames__iter.ctl = this.readUint8();
      frames__iter.visit_pc = this.readUint32("little_endian");
      value.frames.push(frames__iter);
    }
    value.open_upvalues = [];
    const open_upvalues_length = this.readUint16("little_endian");
    for (let i = 0; i < open_upvalues_length; i++) {
      let open_upvalues__iter: any;
      open_upvalues__iter = {};
      open_upvalues__iter.stack_index = this.readUint32("little_endian");
      open_upvalues__iter.upvalue_id = this.readUint32("little_endian");
      value.open_upvalues.push(open_upvalues__iter);
    }
    value.loaded_chunks = [];
    const loaded_chunks_length = this.readUint32("little_endian");
    for (let i = 0; i < loaded_chunks_length; i++) {
      let loaded_chunks__iter: any;
      loaded_chunks__iter = {};
      loaded_chunks__iter.source = [];
      const loaded_chunks__iter_source_length = this.readUint32("little_endian");
      for (let i = 0; i < loaded_chunks__iter_source_length; i++) {
        let loaded_chunks__iter_source__iter: any;
        loaded_chunks__iter_source__iter = this.readUint8();
        loaded_chunks__iter.source.push(loaded_chunks__iter_source__iter);
      }
      loaded_chunks__iter.name = [];
      const loaded_chunks__iter_name_length = this.readUint32("little_endian");
      for (let i = 0; i < loaded_chunks__iter_name_length; i++) {
        let loaded_chunks__iter_name__iter: any;
        loaded_chunks__iter_name__iter = this.readUint8();
        loaded_chunks__iter.name.push(loaded_chunks__iter_name__iter);
      }
      loaded_chunks__iter.owner = this.readUint32("little_endian");
      value.loaded_chunks.push(loaded_chunks__iter);
    }
    value.current_id = this.readUint32("little_endian");
    value.main_context = [];
    const main_context_length = this.readUint8();
    for (let i = 0; i < main_context_length; i++) {
      let main_context__iter: any;
      main_context__iter = {};
      main_context__iter.stack = [];
      const main_context__iter_stack_length = this.readUint32("little_endian");
      for (let i = 0; i < main_context__iter_stack_length; i++) {
        let main_context__iter_stack__iter: any;
        main_context__iter_stack__iter = {};
        main_context__iter_stack__iter.tag = this.readUint8();
        if (main_context__iter_stack__iter.tag === 0) {
          const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), main_context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          main_context__iter_stack__iter.body = { type: 'ConstNil', value: payload };
        }
        else if (main_context__iter_stack__iter.tag === 1) {
          const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), main_context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          main_context__iter_stack__iter.body = { type: 'ConstBool', value: payload };
        }
        else if (main_context__iter_stack__iter.tag === 2) {
          const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), main_context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          main_context__iter_stack__iter.body = { type: 'ConstInt', value: payload };
        }
        else if (main_context__iter_stack__iter.tag === 3) {
          const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), main_context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          main_context__iter_stack__iter.body = { type: 'ConstFloat', value: payload };
        }
        else if (main_context__iter_stack__iter.tag === 4) {
          const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), main_context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          main_context__iter_stack__iter.body = { type: 'HeapRef', value: payload };
        }
        else if (main_context__iter_stack__iter.tag === 255) {
          const decoder = new DeadSlotDecoder(this.bytes.slice(this.byteOffset), main_context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          main_context__iter_stack__iter.body = { type: 'DeadSlot', value: payload };
        } else {
          throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${main_context__iter_stack__iter.tag}`);
        }
        main_context__iter.stack.push(main_context__iter_stack__iter);
      }
      main_context__iter.frames = [];
      const main_context__iter_frames_length = this.readUint16("little_endian");
      for (let i = 0; i < main_context__iter_frames_length; i++) {
        let main_context__iter_frames__iter: any;
        main_context__iter_frames__iter = {};
        main_context__iter_frames__iter.closure_id = this.readUint32("little_endian");
        main_context__iter_frames__iter.pc = this.readUint32("little_endian");
        main_context__iter_frames__iter.base = this.readUint32("little_endian");
        main_context__iter_frames__iter.ret_dest = this.readUint16("little_endian");
        main_context__iter_frames__iter.ret_count = this.readUint16("little_endian");
        main_context__iter_frames__iter.varargs_base = this.readUint32("little_endian");
        main_context__iter_frames__iter.varargs_count = this.readUint32("little_endian");
        main_context__iter_frames__iter.ctl = this.readUint8();
        main_context__iter_frames__iter.visit_pc = this.readUint32("little_endian");
        main_context__iter.frames.push(main_context__iter_frames__iter);
      }
      main_context__iter.open_upvalues = [];
      const main_context__iter_open_upvalues_length = this.readUint16("little_endian");
      for (let i = 0; i < main_context__iter_open_upvalues_length; i++) {
        let main_context__iter_open_upvalues__iter: any;
        main_context__iter_open_upvalues__iter = {};
        main_context__iter_open_upvalues__iter.stack_index = this.readUint32("little_endian");
        main_context__iter_open_upvalues__iter.upvalue_id = this.readUint32("little_endian");
        main_context__iter.open_upvalues.push(main_context__iter_open_upvalues__iter);
      }
      value.main_context.push(main_context__iter);
    }
    value.task_lib_id = this.readUint32("little_endian");
    value.aio_ops_id = this.readUint32("little_endian");
    value.aio_next_id = this.readUint64("little_endian");
    value.vm_state = {};
    value.vm_state.rng = [];
    const vm_state_rng_length = this.readUint8();
    for (let i = 0; i < vm_state_rng_length; i++) {
      let vm_state_rng__iter: any;
      vm_state_rng__iter = this.readUint64("little_endian");
      value.vm_state.rng.push(vm_state_rng__iter);
    }
    value.vm_state.safepoint_seq = this.readUint64("little_endian");
    value.vm_state.committed_effect_seq = this.readUint64("little_endian");
    value.vm_state.effect_cursor = this.readUint64("little_endian");
    value.vm_state.warn_enabled = this.readUint8();
    value.vm_state.io_errors = this.readUint8();
    value.vm_state.io_errors_pinned = this.readUint8();
    value.vm_state.unicode_version_pinned = this.readUint8();
    value.vm_state.system_groups = this.readUint8();
    value.vm_state.exit_status = this.readInt32("little_endian");
    value.vm_state.clock_last_ns = this.readInt64("little_endian");
    value.host_roots = {};
    value.host_roots.refs = [];
    const host_roots_refs_length = this.readUint32("little_endian");
    for (let i = 0; i < host_roots_refs_length; i++) {
      let host_roots_refs__iter: any;
      host_roots_refs__iter = {};
      host_roots_refs__iter.value = {};
      host_roots_refs__iter.value.tag = this.readUint8();
      if (host_roots_refs__iter.value.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), host_roots_refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        host_roots_refs__iter.value.body = { type: 'ConstNil', value: payload };
      }
      else if (host_roots_refs__iter.value.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), host_roots_refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        host_roots_refs__iter.value.body = { type: 'ConstBool', value: payload };
      }
      else if (host_roots_refs__iter.value.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), host_roots_refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        host_roots_refs__iter.value.body = { type: 'ConstInt', value: payload };
      }
      else if (host_roots_refs__iter.value.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), host_roots_refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        host_roots_refs__iter.value.body = { type: 'ConstFloat', value: payload };
      }
      else if (host_roots_refs__iter.value.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), host_roots_refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        host_roots_refs__iter.value.body = { type: 'HeapRef', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${host_roots_refs__iter.value.tag}`);
      }
      host_roots_refs__iter.generation = this.readUint32("little_endian");
      value.host_roots.refs.push(host_roots_refs__iter);
    }
    value.host_roots.free = [];
    const host_roots_free_length = this.readUint32("little_endian");
    for (let i = 0; i < host_roots_free_length; i++) {
      let host_roots_free__iter: any;
      host_roots_free__iter = this.readUint32("little_endian");
      value.host_roots.free.push(host_roots_free__iter);
    }
    value.host_roots.parked = [];
    const host_roots_parked_length = this.readUint32("little_endian");
    for (let i = 0; i < host_roots_parked_length; i++) {
      let host_roots_parked__iter: any;
      host_roots_parked__iter = {};
      host_roots_parked__iter.tag = this.readUint8();
      if (host_roots_parked__iter.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), host_roots_parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        host_roots_parked__iter.body = { type: 'ConstNil', value: payload };
      }
      else if (host_roots_parked__iter.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), host_roots_parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        host_roots_parked__iter.body = { type: 'ConstBool', value: payload };
      }
      else if (host_roots_parked__iter.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), host_roots_parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        host_roots_parked__iter.body = { type: 'ConstInt', value: payload };
      }
      else if (host_roots_parked__iter.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), host_roots_parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        host_roots_parked__iter.body = { type: 'ConstFloat', value: payload };
      }
      else if (host_roots_parked__iter.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), host_roots_parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        host_roots_parked__iter.body = { type: 'HeapRef', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${host_roots_parked__iter.tag}`);
      }
      value.host_roots.parked.push(host_roots_parked__iter);
    }
    value.host_entry = [];
    const host_entry_length = this.readUint8();
    for (let i = 0; i < host_entry_length; i++) {
      let host_entry__iter: any;
      host_entry__iter = {};
      host_entry__iter.entry_top = this.readUint32("little_endian");
      host_entry__iter.base = this.readUint32("little_endian");
      host_entry__iter.want = this.readUint64("little_endian");
      host_entry__iter.begin = this.readUint64("little_endian");
      value.host_entry.push(host_entry__iter);
    }
    value.next_display_number = this.readUint64("little_endian");
    value.display_numbers = [];
    const display_numbers_length = this.readUint32("little_endian");
    for (let i = 0; i < display_numbers_length; i++) {
      let display_numbers__iter: any;
      display_numbers__iter = {};
      display_numbers__iter.object_id = this.readUint32("little_endian");
      display_numbers__iter.number = this.readUint64("little_endian");
      value.display_numbers.push(display_numbers__iter);
    }
    value.pkg_map = {};
    value.pkg_map.has_project_root = this.readUint8();
    value.pkg_map.owners = [];
    const pkg_map_owners_length = this.readUint32("little_endian");
    for (let i = 0; i < pkg_map_owners_length; i++) {
      let pkg_map_owners__iter: any;
      pkg_map_owners__iter = {};
      pkg_map_owners__iter.kind = this.readUint8();
      pkg_map_owners__iter.key_prefix = [];
      const pkg_map_owners__iter_key_prefix_length = this.readUint32("little_endian");
      for (let i = 0; i < pkg_map_owners__iter_key_prefix_length; i++) {
        let pkg_map_owners__iter_key_prefix__iter: any;
        pkg_map_owners__iter_key_prefix__iter = this.readUint8();
        pkg_map_owners__iter.key_prefix.push(pkg_map_owners__iter_key_prefix__iter);
      }
      pkg_map_owners__iter.shown_prefix = [];
      const pkg_map_owners__iter_shown_prefix_length = this.readUint32("little_endian");
      for (let i = 0; i < pkg_map_owners__iter_shown_prefix_length; i++) {
        let pkg_map_owners__iter_shown_prefix__iter: any;
        pkg_map_owners__iter_shown_prefix__iter = this.readUint8();
        pkg_map_owners__iter.shown_prefix.push(pkg_map_owners__iter_shown_prefix__iter);
      }
      pkg_map_owners__iter.deps = [];
      const pkg_map_owners__iter_deps_length = this.readUint32("little_endian");
      for (let i = 0; i < pkg_map_owners__iter_deps_length; i++) {
        let pkg_map_owners__iter_deps__iter: any;
        pkg_map_owners__iter_deps__iter = {};
        pkg_map_owners__iter_deps__iter.key = [];
        const pkg_map_owners__iter_deps__iter_key_length = this.readUint32("little_endian");
        for (let i = 0; i < pkg_map_owners__iter_deps__iter_key_length; i++) {
          let pkg_map_owners__iter_deps__iter_key__iter: any;
          pkg_map_owners__iter_deps__iter_key__iter = this.readUint8();
          pkg_map_owners__iter_deps__iter.key.push(pkg_map_owners__iter_deps__iter_key__iter);
        }
        pkg_map_owners__iter_deps__iter.owner = this.readUint32("little_endian");
        pkg_map_owners__iter.deps.push(pkg_map_owners__iter_deps__iter);
      }
      value.pkg_map.owners.push(pkg_map_owners__iter);
    }
    value.pkg_resolved = [];
    const pkg_resolved_length = this.readUint32("little_endian");
    for (let i = 0; i < pkg_resolved_length; i++) {
      let pkg_resolved__iter: any;
      pkg_resolved__iter = {};
      pkg_resolved__iter.owner = this.readUint32("little_endian");
      pkg_resolved__iter.name = [];
      const pkg_resolved__iter_name_length = this.readUint32("little_endian");
      for (let i = 0; i < pkg_resolved__iter_name_length; i++) {
        let pkg_resolved__iter_name__iter: any;
        pkg_resolved__iter_name__iter = this.readUint8();
        pkg_resolved__iter.name.push(pkg_resolved__iter_name__iter);
      }
      pkg_resolved__iter.key = [];
      const pkg_resolved__iter_key_length = this.readUint32("little_endian");
      for (let i = 0; i < pkg_resolved__iter_key_length; i++) {
        let pkg_resolved__iter_key__iter: any;
        pkg_resolved__iter_key__iter = this.readUint8();
        pkg_resolved__iter.key.push(pkg_resolved__iter_key__iter);
      }
      value.pkg_resolved.push(pkg_resolved__iter);
    }
    return value;
  }
}

/**
 * A non-string heap object's program-visible display number. Keyframes carry only assigned entries, ordered by number. The next display number is stored separately and starts at 1.
 */
export interface DisplayNumberInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  object_id: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  number: bigint;
}

/**
 * A non-string heap object's program-visible display number. Keyframes carry only assigned entries, ordered by number. The next display number is stored separately and starts at 1.
 */
export interface DisplayNumberOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  object_id: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  number: bigint;
}

export type DisplayNumber = DisplayNumberOutput;

export class DisplayNumberEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: DisplayNumberInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.object_id, "little_endian");
    this.writeUint64(value.number, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a DisplayNumber value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: DisplayNumber): number {
    return 12; // object_id + number
  }
}

export class DisplayNumberDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): DisplayNumberOutput {
    const value: any = {};

    value.object_id = this.readUint32("little_endian");
    value.number = this.readUint64("little_endian");
    return value;
  }
}

/**
 * Doc 86 §9.6 (v28): the outermost host entry a keyframe was taken inside, so a restored VM runs that entry to its boundary (`Vm.resumeHostEntry`) as the live one did. `entry_top` is the stack top before the entry laid out its arguments, `base` the callee's window (above the arguments when a vararg callee got surplus ones), `want` the results the host asked for, and `begin` the effect log's length when the entry began, where its `call_begin` record sits.
 */
export interface HostEntryInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  entry_top: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  base: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  want: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  begin: bigint;
}

/**
 * Doc 86 §9.6 (v28): the outermost host entry a keyframe was taken inside, so a restored VM runs that entry to its boundary (`Vm.resumeHostEntry`) as the live one did. `entry_top` is the stack top before the entry laid out its arguments, `base` the callee's window (above the arguments when a vararg callee got surplus ones), `want` the results the host asked for, and `begin` the effect log's length when the entry began, where its `call_begin` record sits.
 */
export interface HostEntryOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  entry_top: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  base: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  want: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  begin: bigint;
}

export type HostEntry = HostEntryOutput;

export class HostEntryEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HostEntryInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.entry_top, "little_endian");
    this.writeUint32(value.base, "little_endian");
    this.writeUint64(value.want, "little_endian");
    this.writeUint64(value.begin, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HostEntry value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HostEntry): number {
    return 24; // entry_top + base + want + begin
  }
}

export class HostEntryDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HostEntryOutput {
    const value: any = {};

    value.entry_top = this.readUint32("little_endian");
    value.base = this.readUint32("little_endian");
    value.want = this.readUint64("little_endian");
    value.begin = this.readUint64("little_endian");
    return value;
  }
}

/**
 * One `mh_ref` slot (doc 59 §3.2): the value it roots (nil once freed) and the slot's generation, which a freed-and-reused slot bumps.
 */
export interface HostRefInput {
  /**
   * A live runtime Value on the wire (src/value.zig). `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4) — the same ordinals as ConstValue. Unlike a trace ConstValue, a heap_ref here may reference ANY heap object (table/closure/string/...), carried as the referenced object's id (HeapRef).
   */
  value: SnapValueInput;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  generation: number;
}

/**
 * One `mh_ref` slot (doc 59 §3.2): the value it roots (nil once freed) and the slot's generation, which a freed-and-reused slot bumps.
 */
export interface HostRefOutput {
  /**
   * A live runtime Value on the wire (src/value.zig). `tag` mirrors mahina's Value.Tag enum (nil=0, boolean=1, int=2, float=3, heap_ref=4) — the same ordinals as ConstValue. Unlike a trace ConstValue, a heap_ref here may reference ANY heap object (table/closure/string/...), carried as the referenced object's id (HeapRef).
   */
  value: SnapValueOutput;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  generation: number;
}

export type HostRef = HostRefOutput;

export class HostRefEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HostRefInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    const encoder_value = new SnapValueEncoder();
    const encoded_value = encoder_value.encode(value.value);
    for (const byte of encoded_value) {
      this.writeUint8(byte);
    }
    this.writeUint32(value.generation, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HostRef value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HostRef): number {
    let size = 0;
    // value: custom type (SnapValue)
    const value_encoder = new SnapValueEncoder();
    size += value_encoder.calculateSize(value.value);
    size += 4; // generation
    return size;
  }
}

export class HostRefDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HostRefOutput {
    const value: any = {};

    value.value = {};
    value.value.tag = this.readUint8();
    if (value.value.tag === 0) {
      const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'ConstNil', value: payload };
    }
    else if (value.value.tag === 1) {
      const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'ConstBool', value: payload };
    }
    else if (value.value.tag === 2) {
      const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'ConstInt', value: payload };
    }
    else if (value.value.tag === 3) {
      const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'ConstFloat', value: payload };
    }
    else if (value.value.tag === 4) {
      const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'HeapRef', value: payload };
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${value.value.tag}`);
    }
    value.generation = this.readUint32("little_endian");
    return value;
  }
}

/**
 * Doc 86 §6.1 (v23): the values an embedding host holds across the C boundary, which root objects as the guest's references do: `refs` is the `mh_ref` table by slot, `free` its free slots in reuse order (the last is reused first), and `parked` the C-boundary park (doc 59 §3.3), inline slots first. A heap value is carried as its object's id, so a restored VM roots the same objects and collects what the original did.
 */
export interface HostRootsInput {
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  refs: HostRefInput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  free: number[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  parked: SnapValueInput[];
}

/**
 * Doc 86 §6.1 (v23): the values an embedding host holds across the C boundary, which root objects as the guest's references do: `refs` is the `mh_ref` table by slot, `free` its free slots in reuse order (the last is reused first), and `parked` the C-boundary park (doc 59 §3.3), inline slots first. A heap value is carried as its object's id, so a restored VM roots the same objects and collects what the original did.
 */
export interface HostRootsOutput {
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  refs: HostRefOutput[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  free: number[];
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  parked: SnapValueOutput[];
}

export type HostRoots = HostRootsOutput;

export class HostRootsEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HostRootsInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.refs.length, "little_endian");
    for (let value_refs__iter_index = 0; value_refs__iter_index < value.refs.length; value_refs__iter_index++) {
      const value_refs__iter = value.refs[value_refs__iter_index];
      const encoder_value_refs__iter = new HostRefEncoder();
      const encoded_value_refs__iter = encoder_value_refs__iter.encode(value_refs__iter);
      for (const byte of encoded_value_refs__iter) {
        this.writeUint8(byte);
      }
    }
    this.writeUint32(value.free.length, "little_endian");
    for (let value_free__iter_index = 0; value_free__iter_index < value.free.length; value_free__iter_index++) {
      const value_free__iter = value.free[value_free__iter_index];
      this.writeUint32(value_free__iter, "little_endian");
    }
    this.writeUint32(value.parked.length, "little_endian");
    for (let value_parked__iter_index = 0; value_parked__iter_index < value.parked.length; value_parked__iter_index++) {
      const value_parked__iter = value.parked[value_parked__iter_index];
      const encoder_value_parked__iter = new SnapValueEncoder();
      const encoded_value_parked__iter = encoder_value_parked__iter.encode(value_parked__iter);
      for (const byte of encoded_value_parked__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HostRoots value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HostRoots): number {
    let size = 0;
    // refs: array (kind: length_prefixed)
    for (const item of value.refs) {
      const refs_itemEncoder = new HostRefEncoder();
      size += refs_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    // free: array (kind: length_prefixed)
    for (const item of value.free) {
      size += 4;
    }
    size += 4; // length prefix (uint32)
    // parked: array (kind: length_prefixed)
    for (const item of value.parked) {
      const parked_itemEncoder = new SnapValueEncoder();
      size += parked_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class HostRootsDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HostRootsOutput {
    const value: any = {};

    value.refs = [];
    const refs_length = this.readUint32("little_endian");
    for (let i = 0; i < refs_length; i++) {
      let refs__iter: any;
      refs__iter = {};
      refs__iter.value = {};
      refs__iter.value.tag = this.readUint8();
      if (refs__iter.value.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        refs__iter.value.body = { type: 'ConstNil', value: payload };
      }
      else if (refs__iter.value.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        refs__iter.value.body = { type: 'ConstBool', value: payload };
      }
      else if (refs__iter.value.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        refs__iter.value.body = { type: 'ConstInt', value: payload };
      }
      else if (refs__iter.value.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        refs__iter.value.body = { type: 'ConstFloat', value: payload };
      }
      else if (refs__iter.value.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        refs__iter.value.body = { type: 'HeapRef', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${refs__iter.value.tag}`);
      }
      refs__iter.generation = this.readUint32("little_endian");
      value.refs.push(refs__iter);
    }
    value.free = [];
    const free_length = this.readUint32("little_endian");
    for (let i = 0; i < free_length; i++) {
      let free__iter: any;
      free__iter = this.readUint32("little_endian");
      value.free.push(free__iter);
    }
    value.parked = [];
    const parked_length = this.readUint32("little_endian");
    for (let i = 0; i < parked_length; i++) {
      let parked__iter: any;
      parked__iter = {};
      parked__iter.tag = this.readUint8();
      if (parked__iter.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        parked__iter.body = { type: 'ConstNil', value: payload };
      }
      else if (parked__iter.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        parked__iter.body = { type: 'ConstBool', value: payload };
      }
      else if (parked__iter.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        parked__iter.body = { type: 'ConstInt', value: payload };
      }
      else if (parked__iter.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        parked__iter.body = { type: 'ConstFloat', value: payload };
      }
      else if (parked__iter.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        parked__iter.body = { type: 'HeapRef', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${parked__iter.tag}`);
      }
      value.parked.push(parked__iter);
    }
    return value;
  }
}

/**
 * Doc 86 §6.1 (v22): the VM state outside the heap that feeds observable behaviour, so a restored VM resumes exactly. `rng` is the PRNG's Xoshiro256 state (empty before the first `random()` seeds it, else its four words); `safepoint_seq` the step the capture stopped at, whose prologue already ran (a resume does not count it again); `committed_effect_seq` the effects committed so far; `effect_cursor` the position in the session's effect log (in record mode the log's length; the log keeps its own encoded size); `warn_enabled`, `io_errors` (0 = raise, 1 = lua) and the two once-per-session pins (`io_errors_pinned`, `unicode_version_pinned`, 0/1) as their VM fields; `system_groups` the installed interface groups as `system.Groups`' bits; `exit_status` (v24) the code `os.exit` ended the run with, which a host reads after the run and may snapshot first (0 when it never ran); `clock_last_ns` (v25) the last clock value the program got, in nanoseconds since its zero, so a restored VM that records continues the clock from there.
 */
export interface VmStateInput {
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  rng: bigint[];
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  safepoint_seq: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  committed_effect_seq: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  effect_cursor: bigint;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  warn_enabled: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  io_errors: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  io_errors_pinned: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  unicode_version_pinned: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  system_groups: number;
  /**
   * 32-bit Signed Integer
   * Fixed-width 32-bit signed integer (-2147483648 to 2147483647). Respects endianness configuration.
   */
  exit_status: number;
  /**
   * 64-bit Signed Integer
   * Fixed-width 64-bit signed integer (-9223372036854775808 to 9223372036854775807). Respects endianness configuration.
   */
  clock_last_ns: bigint;
}

/**
 * Doc 86 §6.1 (v22): the VM state outside the heap that feeds observable behaviour, so a restored VM resumes exactly. `rng` is the PRNG's Xoshiro256 state (empty before the first `random()` seeds it, else its four words); `safepoint_seq` the step the capture stopped at, whose prologue already ran (a resume does not count it again); `committed_effect_seq` the effects committed so far; `effect_cursor` the position in the session's effect log (in record mode the log's length; the log keeps its own encoded size); `warn_enabled`, `io_errors` (0 = raise, 1 = lua) and the two once-per-session pins (`io_errors_pinned`, `unicode_version_pinned`, 0/1) as their VM fields; `system_groups` the installed interface groups as `system.Groups`' bits; `exit_status` (v24) the code `os.exit` ended the run with, which a host reads after the run and may snapshot first (0 when it never ran); `clock_last_ns` (v25) the last clock value the program got, in nanoseconds since its zero, so a restored VM that records continues the clock from there.
 */
export interface VmStateOutput {
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint8
   */
  rng: bigint[];
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  safepoint_seq: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  committed_effect_seq: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  effect_cursor: bigint;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  warn_enabled: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  io_errors: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  io_errors_pinned: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  unicode_version_pinned: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  system_groups: number;
  /**
   * 32-bit Signed Integer
   * Fixed-width 32-bit signed integer (-2147483648 to 2147483647). Respects endianness configuration.
   */
  exit_status: number;
  /**
   * 64-bit Signed Integer
   * Fixed-width 64-bit signed integer (-9223372036854775808 to 9223372036854775807). Respects endianness configuration.
   */
  clock_last_ns: bigint;
}

export type VmState = VmStateOutput;

export class VmStateEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: VmStateInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.rng.length);
    for (let value_rng__iter_index = 0; value_rng__iter_index < value.rng.length; value_rng__iter_index++) {
      const value_rng__iter = value.rng[value_rng__iter_index];
      this.writeUint64(value_rng__iter, "little_endian");
    }
    this.writeUint64(value.safepoint_seq, "little_endian");
    this.writeUint64(value.committed_effect_seq, "little_endian");
    this.writeUint64(value.effect_cursor, "little_endian");
    this.writeUint8(value.warn_enabled);
    this.writeUint8(value.io_errors);
    this.writeUint8(value.io_errors_pinned);
    this.writeUint8(value.unicode_version_pinned);
    this.writeUint8(value.system_groups);
    this.writeInt32(value.exit_status, "little_endian");
    this.writeInt64(value.clock_last_ns, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a VmState value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: VmState): number {
    let size = 0;
    // rng: array (kind: length_prefixed)
    for (const item of value.rng) {
      size += 8;
    }
    size += 42; // length prefix (uint8) + safepoint_seq + committed_effect_seq + effect_cursor + warn_enabled + io_errors + io_errors_pinned + unicode_version_pinned + system_groups + exit_status + clock_last_ns
    return size;
  }
}

export class VmStateDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): VmStateOutput {
    const value: any = {};

    value.rng = [];
    const rng_length = this.readUint8();
    for (let i = 0; i < rng_length; i++) {
      let rng__iter: any;
      rng__iter = this.readUint64("little_endian");
      value.rng.push(rng__iter);
    }
    value.safepoint_seq = this.readUint64("little_endian");
    value.committed_effect_seq = this.readUint64("little_endian");
    value.effect_cursor = this.readUint64("little_endian");
    value.warn_enabled = this.readUint8();
    value.io_errors = this.readUint8();
    value.io_errors_pinned = this.readUint8();
    value.unicode_version_pinned = this.readUint8();
    value.system_groups = this.readUint8();
    value.exit_status = this.readInt32("little_endian");
    value.clock_last_ns = this.readInt64("little_endian");
    return value;
  }
}

/**
 * The top-level keyframe artifact. Versioned independently of TraceFile (its own `version` word) — a distinct record family sharing the same binschema encoding, NOT fused with the trace artifact (docs/design/04: 'two artifacts, one substrate').
 */
export interface SnapshotFileInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  version: number;
  /**
   * A whole-VM state snapshot at one moment (docs/design/04-snapshot-replay-schema.md). The heap is a flat array of EVERY unswept object, in ascending id order (doc 61 Phase K: garbage included, so a restored VM gets the same intern hits and collection points); roots are the globals table id, the shared string-metatable id (1-based optional id: header.id + 1, or 0 = none), the file metatable and the default input and output handles (doc 65; the same 1-based optional ids), the live register window (a slot dead at capture is a DeadSlot tombstone), the active frame closures, and the open upvalues. `gc_target` is the heap's collection target in pacing units (one per object, plus doc 73's charge for every coroutine stack held); restore derives the live-object threshold from it and the restored stacks' charge. F2a captures the final state (empty stack/frames/open_upvalues); F2b adds mid-execution capture. `next_file_id` is the next file handle id to hand out (doc 65 §4.1), a deterministic counter like `next_obj_id`. `next_obj_id` is the heap's monotonic allocation counter (the next `GcHeader.id` to hand out): serialized so restore reproduces the id timeline EXACTLY even when objects were allocated and swept before the cut (a swept object bumped the counter but leaves no entry in `objects`, so reconstructing the counter as max(id)+1 would drift it low and diverge subsequent ids — which are observable via table/pairs ordering). `loaded_chunks` (L-2) carries every runtime-`load`ed chunk's source + name in load order: restore RE-COMPILES each (compile is deterministic) to regenerate identical protos/ids, so a live `load` closure survives snapshot→restore without serializing bytecode. Doc 73: `stack`/`frames`/`open_upvalues` are the RUNNING stack's; `current_id` names the coroutine running it as a 1-based optional id (0 = the main program), and then `main_context` (one entry) holds the main stack, stopped at the resume that started the chain. Doc 73 §7: `task_lib_id` is the task library's function table (1-based optional id; 0 = the program never used async code); its chunk is one of `loaded_chunks`. Doc 73 §7.6: `aio_ops_id` is the table of `aio` operations in flight, by operation id (1-based optional id; 0 = none started yet), and `aio_next_id` the next operation id, a deterministic counter like `next_file_id`. Doc 86 §6.1 (v22): `vm_state` is the VM state outside the heap that feeds observable behaviour; (v23) `host_roots` the values an embedding host holds. Doc 86 §9.6 (v28): `host_entry` holds one HostEntry when the capture was taken inside the outermost entry of an embedding host (a call into the guest that began with the VM idle), and is empty otherwise.
   */
  keyframe: KeyframeInput;
}

/**
 * The top-level keyframe artifact. Versioned independently of TraceFile (its own `version` word) — a distinct record family sharing the same binschema encoding, NOT fused with the trace artifact (docs/design/04: 'two artifacts, one substrate').
 */
export interface SnapshotFileOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  version: number;
  /**
   * A whole-VM state snapshot at one moment (docs/design/04-snapshot-replay-schema.md). The heap is a flat array of EVERY unswept object, in ascending id order (doc 61 Phase K: garbage included, so a restored VM gets the same intern hits and collection points); roots are the globals table id, the shared string-metatable id (1-based optional id: header.id + 1, or 0 = none), the file metatable and the default input and output handles (doc 65; the same 1-based optional ids), the live register window (a slot dead at capture is a DeadSlot tombstone), the active frame closures, and the open upvalues. `gc_target` is the heap's collection target in pacing units (one per object, plus doc 73's charge for every coroutine stack held); restore derives the live-object threshold from it and the restored stacks' charge. F2a captures the final state (empty stack/frames/open_upvalues); F2b adds mid-execution capture. `next_file_id` is the next file handle id to hand out (doc 65 §4.1), a deterministic counter like `next_obj_id`. `next_obj_id` is the heap's monotonic allocation counter (the next `GcHeader.id` to hand out): serialized so restore reproduces the id timeline EXACTLY even when objects were allocated and swept before the cut (a swept object bumped the counter but leaves no entry in `objects`, so reconstructing the counter as max(id)+1 would drift it low and diverge subsequent ids — which are observable via table/pairs ordering). `loaded_chunks` (L-2) carries every runtime-`load`ed chunk's source + name in load order: restore RE-COMPILES each (compile is deterministic) to regenerate identical protos/ids, so a live `load` closure survives snapshot→restore without serializing bytecode. Doc 73: `stack`/`frames`/`open_upvalues` are the RUNNING stack's; `current_id` names the coroutine running it as a 1-based optional id (0 = the main program), and then `main_context` (one entry) holds the main stack, stopped at the resume that started the chain. Doc 73 §7: `task_lib_id` is the task library's function table (1-based optional id; 0 = the program never used async code); its chunk is one of `loaded_chunks`. Doc 73 §7.6: `aio_ops_id` is the table of `aio` operations in flight, by operation id (1-based optional id; 0 = none started yet), and `aio_next_id` the next operation id, a deterministic counter like `next_file_id`. Doc 86 §6.1 (v22): `vm_state` is the VM state outside the heap that feeds observable behaviour; (v23) `host_roots` the values an embedding host holds. Doc 86 §9.6 (v28): `host_entry` holds one HostEntry when the capture was taken inside the outermost entry of an embedding host (a call into the guest that began with the VM idle), and is empty otherwise.
   */
  keyframe: KeyframeOutput;
}

export type SnapshotFile = SnapshotFileOutput;

export class SnapshotFileEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: SnapshotFileInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.version, "little_endian");
    const encoder_keyframe = new KeyframeEncoder();
    const encoded_keyframe = encoder_keyframe.encode(value.keyframe);
    for (const byte of encoded_keyframe) {
      this.writeUint8(byte);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a SnapshotFile value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: SnapshotFile): number {
    let size = 0;
    size += 4; // version
    // keyframe: custom type (Keyframe)
    const keyframe_encoder = new KeyframeEncoder();
    size += keyframe_encoder.calculateSize(value.keyframe);
    return size;
  }
}

export class SnapshotFileDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): SnapshotFileOutput {
    const value: any = {};

    value.version = this.readUint32("little_endian");
    value.keyframe = {};
    value.keyframe.globals_id = this.readUint32("little_endian");
    value.keyframe.string_metatable_id = this.readUint32("little_endian");
    value.keyframe.file_metatable_id = this.readUint32("little_endian");
    value.keyframe.rng_metatable_id = this.readUint32("little_endian");
    value.keyframe.bytes_metatable_id = this.readUint32("little_endian");
    value.keyframe.sha256_metatable_id = this.readUint32("little_endian");
    value.keyframe.regex_metatable_id = this.readUint32("little_endian");
    value.keyframe.io_input_id = this.readUint32("little_endian");
    value.keyframe.io_output_id = this.readUint32("little_endian");
    value.keyframe.next_file_id = this.readUint32("little_endian");
    value.keyframe.next_obj_id = this.readUint32("little_endian");
    value.keyframe.gc_target = this.readUint64("little_endian");
    value.keyframe.objects = [];
    const keyframe_objects_length = this.readUint32("little_endian");
    for (let i = 0; i < keyframe_objects_length; i++) {
      let keyframe_objects__iter: any;
      keyframe_objects__iter = {};
      keyframe_objects__iter.id = this.readUint32("little_endian");
      keyframe_objects__iter.obj_type = this.readUint8();
      if (keyframe_objects__iter.obj_type === 0) {
        const decoder = new HeapStringDecoder(this.bytes.slice(this.byteOffset), keyframe_objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_objects__iter.body = { type: 'HeapString', value: payload };
      }
      else if (keyframe_objects__iter.obj_type === 1) {
        const decoder = new HeapTableDecoder(this.bytes.slice(this.byteOffset), keyframe_objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_objects__iter.body = { type: 'HeapTable', value: payload };
      }
      else if (keyframe_objects__iter.obj_type === 2) {
        const decoder = new HeapClosureDecoder(this.bytes.slice(this.byteOffset), keyframe_objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_objects__iter.body = { type: 'HeapClosure', value: payload };
      }
      else if (keyframe_objects__iter.obj_type === 3) {
        const decoder = new HeapNativeDecoder(this.bytes.slice(this.byteOffset), keyframe_objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_objects__iter.body = { type: 'HeapNative', value: payload };
      }
      else if (keyframe_objects__iter.obj_type === 4) {
        const decoder = new HeapUpvalueDecoder(this.bytes.slice(this.byteOffset), keyframe_objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_objects__iter.body = { type: 'HeapUpvalue', value: payload };
      }
      else if (keyframe_objects__iter.obj_type === 7) {
        const decoder = new HeapFileDecoder(this.bytes.slice(this.byteOffset), keyframe_objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_objects__iter.body = { type: 'HeapFile', value: payload };
      }
      else if (keyframe_objects__iter.obj_type === 8) {
        const decoder = new HeapThreadDecoder(this.bytes.slice(this.byteOffset), keyframe_objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_objects__iter.body = { type: 'HeapThread', value: payload };
      }
      else if (keyframe_objects__iter.obj_type === 9) {
        const decoder = new HeapBytesDecoder(this.bytes.slice(this.byteOffset), keyframe_objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_objects__iter.body = { type: 'HeapBytes', value: payload };
      }
      else if (keyframe_objects__iter.obj_type === 10) {
        const decoder = new HeapHostNativeDecoder(this.bytes.slice(this.byteOffset), keyframe_objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_objects__iter.body = { type: 'HeapHostNative', value: payload };
      }
      else if (keyframe_objects__iter.obj_type === 11) {
        const decoder = new HeapRngDecoder(this.bytes.slice(this.byteOffset), keyframe_objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_objects__iter.body = { type: 'HeapRng', value: payload };
      }
      else if (keyframe_objects__iter.obj_type === 12) {
        const decoder = new HeapByteBufferDecoder(this.bytes.slice(this.byteOffset), keyframe_objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_objects__iter.body = { type: 'HeapByteBuffer', value: payload };
      }
      else if (keyframe_objects__iter.obj_type === 13) {
        const decoder = new HeapSha256Decoder(this.bytes.slice(this.byteOffset), keyframe_objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_objects__iter.body = { type: 'HeapSha256', value: payload };
      }
      else if (keyframe_objects__iter.obj_type === 14) {
        const decoder = new HeapRegexDecoder(this.bytes.slice(this.byteOffset), keyframe_objects__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_objects__iter.body = { type: 'HeapRegex', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${keyframe_objects__iter.obj_type}`);
      }
      value.keyframe.objects.push(keyframe_objects__iter);
    }
    value.keyframe.stack = [];
    const keyframe_stack_length = this.readUint32("little_endian");
    for (let i = 0; i < keyframe_stack_length; i++) {
      let keyframe_stack__iter: any;
      keyframe_stack__iter = {};
      keyframe_stack__iter.tag = this.readUint8();
      if (keyframe_stack__iter.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), keyframe_stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_stack__iter.body = { type: 'ConstNil', value: payload };
      }
      else if (keyframe_stack__iter.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), keyframe_stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_stack__iter.body = { type: 'ConstBool', value: payload };
      }
      else if (keyframe_stack__iter.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), keyframe_stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_stack__iter.body = { type: 'ConstInt', value: payload };
      }
      else if (keyframe_stack__iter.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), keyframe_stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_stack__iter.body = { type: 'ConstFloat', value: payload };
      }
      else if (keyframe_stack__iter.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), keyframe_stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_stack__iter.body = { type: 'HeapRef', value: payload };
      }
      else if (keyframe_stack__iter.tag === 255) {
        const decoder = new DeadSlotDecoder(this.bytes.slice(this.byteOffset), keyframe_stack__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_stack__iter.body = { type: 'DeadSlot', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${keyframe_stack__iter.tag}`);
      }
      value.keyframe.stack.push(keyframe_stack__iter);
    }
    value.keyframe.frames = [];
    const keyframe_frames_length = this.readUint16("little_endian");
    for (let i = 0; i < keyframe_frames_length; i++) {
      let keyframe_frames__iter: any;
      keyframe_frames__iter = {};
      keyframe_frames__iter.closure_id = this.readUint32("little_endian");
      keyframe_frames__iter.pc = this.readUint32("little_endian");
      keyframe_frames__iter.base = this.readUint32("little_endian");
      keyframe_frames__iter.ret_dest = this.readUint16("little_endian");
      keyframe_frames__iter.ret_count = this.readUint16("little_endian");
      keyframe_frames__iter.varargs_base = this.readUint32("little_endian");
      keyframe_frames__iter.varargs_count = this.readUint32("little_endian");
      keyframe_frames__iter.ctl = this.readUint8();
      keyframe_frames__iter.visit_pc = this.readUint32("little_endian");
      value.keyframe.frames.push(keyframe_frames__iter);
    }
    value.keyframe.open_upvalues = [];
    const keyframe_open_upvalues_length = this.readUint16("little_endian");
    for (let i = 0; i < keyframe_open_upvalues_length; i++) {
      let keyframe_open_upvalues__iter: any;
      keyframe_open_upvalues__iter = {};
      keyframe_open_upvalues__iter.stack_index = this.readUint32("little_endian");
      keyframe_open_upvalues__iter.upvalue_id = this.readUint32("little_endian");
      value.keyframe.open_upvalues.push(keyframe_open_upvalues__iter);
    }
    value.keyframe.loaded_chunks = [];
    const keyframe_loaded_chunks_length = this.readUint32("little_endian");
    for (let i = 0; i < keyframe_loaded_chunks_length; i++) {
      let keyframe_loaded_chunks__iter: any;
      keyframe_loaded_chunks__iter = {};
      keyframe_loaded_chunks__iter.source = [];
      const keyframe_loaded_chunks__iter_source_length = this.readUint32("little_endian");
      for (let i = 0; i < keyframe_loaded_chunks__iter_source_length; i++) {
        let keyframe_loaded_chunks__iter_source__iter: any;
        keyframe_loaded_chunks__iter_source__iter = this.readUint8();
        keyframe_loaded_chunks__iter.source.push(keyframe_loaded_chunks__iter_source__iter);
      }
      keyframe_loaded_chunks__iter.name = [];
      const keyframe_loaded_chunks__iter_name_length = this.readUint32("little_endian");
      for (let i = 0; i < keyframe_loaded_chunks__iter_name_length; i++) {
        let keyframe_loaded_chunks__iter_name__iter: any;
        keyframe_loaded_chunks__iter_name__iter = this.readUint8();
        keyframe_loaded_chunks__iter.name.push(keyframe_loaded_chunks__iter_name__iter);
      }
      keyframe_loaded_chunks__iter.owner = this.readUint32("little_endian");
      value.keyframe.loaded_chunks.push(keyframe_loaded_chunks__iter);
    }
    value.keyframe.current_id = this.readUint32("little_endian");
    value.keyframe.main_context = [];
    const keyframe_main_context_length = this.readUint8();
    for (let i = 0; i < keyframe_main_context_length; i++) {
      let keyframe_main_context__iter: any;
      keyframe_main_context__iter = {};
      keyframe_main_context__iter.stack = [];
      const keyframe_main_context__iter_stack_length = this.readUint32("little_endian");
      for (let i = 0; i < keyframe_main_context__iter_stack_length; i++) {
        let keyframe_main_context__iter_stack__iter: any;
        keyframe_main_context__iter_stack__iter = {};
        keyframe_main_context__iter_stack__iter.tag = this.readUint8();
        if (keyframe_main_context__iter_stack__iter.tag === 0) {
          const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), keyframe_main_context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          keyframe_main_context__iter_stack__iter.body = { type: 'ConstNil', value: payload };
        }
        else if (keyframe_main_context__iter_stack__iter.tag === 1) {
          const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), keyframe_main_context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          keyframe_main_context__iter_stack__iter.body = { type: 'ConstBool', value: payload };
        }
        else if (keyframe_main_context__iter_stack__iter.tag === 2) {
          const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), keyframe_main_context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          keyframe_main_context__iter_stack__iter.body = { type: 'ConstInt', value: payload };
        }
        else if (keyframe_main_context__iter_stack__iter.tag === 3) {
          const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), keyframe_main_context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          keyframe_main_context__iter_stack__iter.body = { type: 'ConstFloat', value: payload };
        }
        else if (keyframe_main_context__iter_stack__iter.tag === 4) {
          const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), keyframe_main_context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          keyframe_main_context__iter_stack__iter.body = { type: 'HeapRef', value: payload };
        }
        else if (keyframe_main_context__iter_stack__iter.tag === 255) {
          const decoder = new DeadSlotDecoder(this.bytes.slice(this.byteOffset), keyframe_main_context__iter_stack__iter);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          keyframe_main_context__iter_stack__iter.body = { type: 'DeadSlot', value: payload };
        } else {
          throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${keyframe_main_context__iter_stack__iter.tag}`);
        }
        keyframe_main_context__iter.stack.push(keyframe_main_context__iter_stack__iter);
      }
      keyframe_main_context__iter.frames = [];
      const keyframe_main_context__iter_frames_length = this.readUint16("little_endian");
      for (let i = 0; i < keyframe_main_context__iter_frames_length; i++) {
        let keyframe_main_context__iter_frames__iter: any;
        keyframe_main_context__iter_frames__iter = {};
        keyframe_main_context__iter_frames__iter.closure_id = this.readUint32("little_endian");
        keyframe_main_context__iter_frames__iter.pc = this.readUint32("little_endian");
        keyframe_main_context__iter_frames__iter.base = this.readUint32("little_endian");
        keyframe_main_context__iter_frames__iter.ret_dest = this.readUint16("little_endian");
        keyframe_main_context__iter_frames__iter.ret_count = this.readUint16("little_endian");
        keyframe_main_context__iter_frames__iter.varargs_base = this.readUint32("little_endian");
        keyframe_main_context__iter_frames__iter.varargs_count = this.readUint32("little_endian");
        keyframe_main_context__iter_frames__iter.ctl = this.readUint8();
        keyframe_main_context__iter_frames__iter.visit_pc = this.readUint32("little_endian");
        keyframe_main_context__iter.frames.push(keyframe_main_context__iter_frames__iter);
      }
      keyframe_main_context__iter.open_upvalues = [];
      const keyframe_main_context__iter_open_upvalues_length = this.readUint16("little_endian");
      for (let i = 0; i < keyframe_main_context__iter_open_upvalues_length; i++) {
        let keyframe_main_context__iter_open_upvalues__iter: any;
        keyframe_main_context__iter_open_upvalues__iter = {};
        keyframe_main_context__iter_open_upvalues__iter.stack_index = this.readUint32("little_endian");
        keyframe_main_context__iter_open_upvalues__iter.upvalue_id = this.readUint32("little_endian");
        keyframe_main_context__iter.open_upvalues.push(keyframe_main_context__iter_open_upvalues__iter);
      }
      value.keyframe.main_context.push(keyframe_main_context__iter);
    }
    value.keyframe.task_lib_id = this.readUint32("little_endian");
    value.keyframe.aio_ops_id = this.readUint32("little_endian");
    value.keyframe.aio_next_id = this.readUint64("little_endian");
    value.keyframe.vm_state = {};
    value.keyframe.vm_state.rng = [];
    const keyframe_vm_state_rng_length = this.readUint8();
    for (let i = 0; i < keyframe_vm_state_rng_length; i++) {
      let keyframe_vm_state_rng__iter: any;
      keyframe_vm_state_rng__iter = this.readUint64("little_endian");
      value.keyframe.vm_state.rng.push(keyframe_vm_state_rng__iter);
    }
    value.keyframe.vm_state.safepoint_seq = this.readUint64("little_endian");
    value.keyframe.vm_state.committed_effect_seq = this.readUint64("little_endian");
    value.keyframe.vm_state.effect_cursor = this.readUint64("little_endian");
    value.keyframe.vm_state.warn_enabled = this.readUint8();
    value.keyframe.vm_state.io_errors = this.readUint8();
    value.keyframe.vm_state.io_errors_pinned = this.readUint8();
    value.keyframe.vm_state.unicode_version_pinned = this.readUint8();
    value.keyframe.vm_state.system_groups = this.readUint8();
    value.keyframe.vm_state.exit_status = this.readInt32("little_endian");
    value.keyframe.vm_state.clock_last_ns = this.readInt64("little_endian");
    value.keyframe.host_roots = {};
    value.keyframe.host_roots.refs = [];
    const keyframe_host_roots_refs_length = this.readUint32("little_endian");
    for (let i = 0; i < keyframe_host_roots_refs_length; i++) {
      let keyframe_host_roots_refs__iter: any;
      keyframe_host_roots_refs__iter = {};
      keyframe_host_roots_refs__iter.value = {};
      keyframe_host_roots_refs__iter.value.tag = this.readUint8();
      if (keyframe_host_roots_refs__iter.value.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), keyframe_host_roots_refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_host_roots_refs__iter.value.body = { type: 'ConstNil', value: payload };
      }
      else if (keyframe_host_roots_refs__iter.value.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), keyframe_host_roots_refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_host_roots_refs__iter.value.body = { type: 'ConstBool', value: payload };
      }
      else if (keyframe_host_roots_refs__iter.value.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), keyframe_host_roots_refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_host_roots_refs__iter.value.body = { type: 'ConstInt', value: payload };
      }
      else if (keyframe_host_roots_refs__iter.value.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), keyframe_host_roots_refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_host_roots_refs__iter.value.body = { type: 'ConstFloat', value: payload };
      }
      else if (keyframe_host_roots_refs__iter.value.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), keyframe_host_roots_refs__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_host_roots_refs__iter.value.body = { type: 'HeapRef', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${keyframe_host_roots_refs__iter.value.tag}`);
      }
      keyframe_host_roots_refs__iter.generation = this.readUint32("little_endian");
      value.keyframe.host_roots.refs.push(keyframe_host_roots_refs__iter);
    }
    value.keyframe.host_roots.free = [];
    const keyframe_host_roots_free_length = this.readUint32("little_endian");
    for (let i = 0; i < keyframe_host_roots_free_length; i++) {
      let keyframe_host_roots_free__iter: any;
      keyframe_host_roots_free__iter = this.readUint32("little_endian");
      value.keyframe.host_roots.free.push(keyframe_host_roots_free__iter);
    }
    value.keyframe.host_roots.parked = [];
    const keyframe_host_roots_parked_length = this.readUint32("little_endian");
    for (let i = 0; i < keyframe_host_roots_parked_length; i++) {
      let keyframe_host_roots_parked__iter: any;
      keyframe_host_roots_parked__iter = {};
      keyframe_host_roots_parked__iter.tag = this.readUint8();
      if (keyframe_host_roots_parked__iter.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), keyframe_host_roots_parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_host_roots_parked__iter.body = { type: 'ConstNil', value: payload };
      }
      else if (keyframe_host_roots_parked__iter.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), keyframe_host_roots_parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_host_roots_parked__iter.body = { type: 'ConstBool', value: payload };
      }
      else if (keyframe_host_roots_parked__iter.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), keyframe_host_roots_parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_host_roots_parked__iter.body = { type: 'ConstInt', value: payload };
      }
      else if (keyframe_host_roots_parked__iter.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), keyframe_host_roots_parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_host_roots_parked__iter.body = { type: 'ConstFloat', value: payload };
      }
      else if (keyframe_host_roots_parked__iter.tag === 4) {
        const decoder = new HeapRefDecoder(this.bytes.slice(this.byteOffset), keyframe_host_roots_parked__iter);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        keyframe_host_roots_parked__iter.body = { type: 'HeapRef', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${keyframe_host_roots_parked__iter.tag}`);
      }
      value.keyframe.host_roots.parked.push(keyframe_host_roots_parked__iter);
    }
    value.keyframe.host_entry = [];
    const keyframe_host_entry_length = this.readUint8();
    for (let i = 0; i < keyframe_host_entry_length; i++) {
      let keyframe_host_entry__iter: any;
      keyframe_host_entry__iter = {};
      keyframe_host_entry__iter.entry_top = this.readUint32("little_endian");
      keyframe_host_entry__iter.base = this.readUint32("little_endian");
      keyframe_host_entry__iter.want = this.readUint64("little_endian");
      keyframe_host_entry__iter.begin = this.readUint64("little_endian");
      value.keyframe.host_entry.push(keyframe_host_entry__iter);
    }
    value.keyframe.next_display_number = this.readUint64("little_endian");
    value.keyframe.display_numbers = [];
    const keyframe_display_numbers_length = this.readUint32("little_endian");
    for (let i = 0; i < keyframe_display_numbers_length; i++) {
      let keyframe_display_numbers__iter: any;
      keyframe_display_numbers__iter = {};
      keyframe_display_numbers__iter.object_id = this.readUint32("little_endian");
      keyframe_display_numbers__iter.number = this.readUint64("little_endian");
      value.keyframe.display_numbers.push(keyframe_display_numbers__iter);
    }
    value.keyframe.pkg_map = {};
    value.keyframe.pkg_map.has_project_root = this.readUint8();
    value.keyframe.pkg_map.owners = [];
    const keyframe_pkg_map_owners_length = this.readUint32("little_endian");
    for (let i = 0; i < keyframe_pkg_map_owners_length; i++) {
      let keyframe_pkg_map_owners__iter: any;
      keyframe_pkg_map_owners__iter = {};
      keyframe_pkg_map_owners__iter.kind = this.readUint8();
      keyframe_pkg_map_owners__iter.key_prefix = [];
      const keyframe_pkg_map_owners__iter_key_prefix_length = this.readUint32("little_endian");
      for (let i = 0; i < keyframe_pkg_map_owners__iter_key_prefix_length; i++) {
        let keyframe_pkg_map_owners__iter_key_prefix__iter: any;
        keyframe_pkg_map_owners__iter_key_prefix__iter = this.readUint8();
        keyframe_pkg_map_owners__iter.key_prefix.push(keyframe_pkg_map_owners__iter_key_prefix__iter);
      }
      keyframe_pkg_map_owners__iter.shown_prefix = [];
      const keyframe_pkg_map_owners__iter_shown_prefix_length = this.readUint32("little_endian");
      for (let i = 0; i < keyframe_pkg_map_owners__iter_shown_prefix_length; i++) {
        let keyframe_pkg_map_owners__iter_shown_prefix__iter: any;
        keyframe_pkg_map_owners__iter_shown_prefix__iter = this.readUint8();
        keyframe_pkg_map_owners__iter.shown_prefix.push(keyframe_pkg_map_owners__iter_shown_prefix__iter);
      }
      keyframe_pkg_map_owners__iter.deps = [];
      const keyframe_pkg_map_owners__iter_deps_length = this.readUint32("little_endian");
      for (let i = 0; i < keyframe_pkg_map_owners__iter_deps_length; i++) {
        let keyframe_pkg_map_owners__iter_deps__iter: any;
        keyframe_pkg_map_owners__iter_deps__iter = {};
        keyframe_pkg_map_owners__iter_deps__iter.key = [];
        const keyframe_pkg_map_owners__iter_deps__iter_key_length = this.readUint32("little_endian");
        for (let i = 0; i < keyframe_pkg_map_owners__iter_deps__iter_key_length; i++) {
          let keyframe_pkg_map_owners__iter_deps__iter_key__iter: any;
          keyframe_pkg_map_owners__iter_deps__iter_key__iter = this.readUint8();
          keyframe_pkg_map_owners__iter_deps__iter.key.push(keyframe_pkg_map_owners__iter_deps__iter_key__iter);
        }
        keyframe_pkg_map_owners__iter_deps__iter.owner = this.readUint32("little_endian");
        keyframe_pkg_map_owners__iter.deps.push(keyframe_pkg_map_owners__iter_deps__iter);
      }
      value.keyframe.pkg_map.owners.push(keyframe_pkg_map_owners__iter);
    }
    value.keyframe.pkg_resolved = [];
    const keyframe_pkg_resolved_length = this.readUint32("little_endian");
    for (let i = 0; i < keyframe_pkg_resolved_length; i++) {
      let keyframe_pkg_resolved__iter: any;
      keyframe_pkg_resolved__iter = {};
      keyframe_pkg_resolved__iter.owner = this.readUint32("little_endian");
      keyframe_pkg_resolved__iter.name = [];
      const keyframe_pkg_resolved__iter_name_length = this.readUint32("little_endian");
      for (let i = 0; i < keyframe_pkg_resolved__iter_name_length; i++) {
        let keyframe_pkg_resolved__iter_name__iter: any;
        keyframe_pkg_resolved__iter_name__iter = this.readUint8();
        keyframe_pkg_resolved__iter.name.push(keyframe_pkg_resolved__iter_name__iter);
      }
      keyframe_pkg_resolved__iter.key = [];
      const keyframe_pkg_resolved__iter_key_length = this.readUint32("little_endian");
      for (let i = 0; i < keyframe_pkg_resolved__iter_key_length; i++) {
        let keyframe_pkg_resolved__iter_key__iter: any;
        keyframe_pkg_resolved__iter_key__iter = this.readUint8();
        keyframe_pkg_resolved__iter.key.push(keyframe_pkg_resolved__iter_key__iter);
      }
      value.keyframe.pkg_resolved.push(keyframe_pkg_resolved__iter);
    }
    return value;
  }
}

/**
 * An effect's recorded result. Its OWN tag space (deliberately NOT a Value.Tag mirror like SnapValue): scalars plus an inline string, never a heap_ref. A standalone effect log has no idmap, so a string result (getenv/file_read) is carried as inline length-prefixed bytes (ConstString) and re-interned on replay; tables/closures are never effect results. Doc 65 adds the bytes of a `b`-mode read (EffectBytes, rebuilt into a fresh byte array on replay) and a failed host call (HostFail, its error class). Trace execution events (ExecEvent) carry only tags 0-4. tag: nil=0, bool=1, int=2, float=3, string=4, bytes=5, fail=6.
 */
export interface EffectResultInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  tag: number;
  /**
   * Discriminated Union
   * Type that can be one of several variants, chosen based on a discriminator value. Supports peek-based (read ahead) or field-based (reference earlier field) discrimination.
   *
   * @remarks
   *
   * Discriminator: field 'tag'
   * Variants: 7
   * - ConstNil (when value === 0)
   * - ConstBool (when value === 1)
   * - ConstInt (when value === 2)
   * - ConstFloat (when value === 3)
   * - ConstString (when value === 4)
   * - EffectBytes (when value === 5)
   * - HostFail (when value === 6)
   */
  body: { type: 'ConstNil'; value: ConstNilInput } | { type: 'ConstBool'; value: ConstBoolInput } | { type: 'ConstInt'; value: ConstIntInput } | { type: 'ConstFloat'; value: ConstFloatInput } | { type: 'ConstString'; value: ConstStringInput } | { type: 'EffectBytes'; value: EffectBytesInput } | { type: 'HostFail'; value: HostFailInput };
}

/**
 * An effect's recorded result. Its OWN tag space (deliberately NOT a Value.Tag mirror like SnapValue): scalars plus an inline string, never a heap_ref. A standalone effect log has no idmap, so a string result (getenv/file_read) is carried as inline length-prefixed bytes (ConstString) and re-interned on replay; tables/closures are never effect results. Doc 65 adds the bytes of a `b`-mode read (EffectBytes, rebuilt into a fresh byte array on replay) and a failed host call (HostFail, its error class). Trace execution events (ExecEvent) carry only tags 0-4. tag: nil=0, bool=1, int=2, float=3, string=4, bytes=5, fail=6.
 */
export interface EffectResultOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  tag: number;
  /**
   * Discriminated Union
   * Type that can be one of several variants, chosen based on a discriminator value. Supports peek-based (read ahead) or field-based (reference earlier field) discrimination.
   *
   * @remarks
   *
   * Discriminator: field 'tag'
   * Variants: 7
   * - ConstNil (when value === 0)
   * - ConstBool (when value === 1)
   * - ConstInt (when value === 2)
   * - ConstFloat (when value === 3)
   * - ConstString (when value === 4)
   * - EffectBytes (when value === 5)
   * - HostFail (when value === 6)
   */
  body: { type: 'ConstNil'; value: ConstNilOutput } | { type: 'ConstBool'; value: ConstBoolOutput } | { type: 'ConstInt'; value: ConstIntOutput } | { type: 'ConstFloat'; value: ConstFloatOutput } | { type: 'ConstString'; value: ConstStringOutput } | { type: 'EffectBytes'; value: EffectBytesOutput } | { type: 'HostFail'; value: HostFailOutput };
}

export type EffectResult = EffectResultOutput;

/**
 * Variant tags for EffectResult.body
 */
export const enum EffectResultBodyVariant {
  ConstNil = 'ConstNil',
  ConstBool = 'ConstBool',
  ConstInt = 'ConstInt',
  ConstFloat = 'ConstFloat',
  ConstString = 'ConstString',
  EffectBytes = 'EffectBytes',
  HostFail = 'HostFail',
}

export class EffectResultEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: EffectResultInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.tag);
    if (value.body.type === 'ConstNil') {
      const encoder_value = new ConstNilEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstBool') {
      const encoder_value = new ConstBoolEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstInt') {
      const encoder_value = new ConstIntEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstFloat') {
      const encoder_value = new ConstFloatEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'ConstString') {
      const encoder_value = new ConstStringEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'EffectBytes') {
      const encoder_value = new EffectBytesEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    }
    else if (value.body.type === 'HostFail') {
      const encoder_value = new HostFailEncoder();
      const encoded_value = encoder_value.encode(value.body.value);
      for (const byte of encoded_value) {
        this.writeUint8(byte);
      }
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown variant type: ${(value.body as any).type}`);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a EffectResult value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: EffectResult): number {
    let size = 0;
    size += 1; // tag
    if (value.body.type === 'ConstNil') {
      const _enc = new ConstNilEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstBool') {
      const _enc = new ConstBoolEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstInt') {
      const _enc = new ConstIntEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstFloat') {
      const _enc = new ConstFloatEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'ConstString') {
      const _enc = new ConstStringEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'EffectBytes') {
      const _enc = new EffectBytesEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else if (value.body.type === 'HostFail') {
      const _enc = new HostFailEncoder();
      size += _enc.calculateSize(value.body.value);
    }
    else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown variant type for body: ${(value.body as any).type}`);
    }
    return size;
  }
}

export class EffectResultDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): EffectResultOutput {
    const value: any = {};

    value.tag = this.readUint8();
    if (value.tag === 0) {
      const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstNil', value: payload };
    }
    else if (value.tag === 1) {
      const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstBool', value: payload };
    }
    else if (value.tag === 2) {
      const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstInt', value: payload };
    }
    else if (value.tag === 3) {
      const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstFloat', value: payload };
    }
    else if (value.tag === 4) {
      const decoder = new ConstStringDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'ConstString', value: payload };
    }
    else if (value.tag === 5) {
      const decoder = new EffectBytesDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'EffectBytes', value: payload };
    }
    else if (value.tag === 6) {
      const decoder = new HostFailDecoder(this.bytes.slice(this.byteOffset), value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.body = { type: 'HostFail', value: payload };
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${value.tag}`);
    }
    return value;
  }
}

/**
 * The bytes of a `b`-mode read (doc 65 Q1), inline. Not a string: mahina strings are code points, and these need not be UTF-8.
 */
export interface EffectBytesInput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  v: number[];
}

/**
 * The bytes of a `b`-mode read (doc 65 Q1), inline. Not a string: mahina strings are code points, and these need not be UTF-8.
 */
export interface EffectBytesOutput {
  /**
   * Bytes
   * Raw byte array. Sugar for array of uint8 — same wire format, simpler schema definition.
   */
  v: number[];
}

export type EffectBytes = EffectBytesOutput;

export class EffectBytesEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: EffectBytesInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.v.length, "little_endian");
    for (let value_v__iter_index = 0; value_v__iter_index < value.v.length; value_v__iter_index++) {
      const value_v__iter = value.v[value_v__iter_index];
      this.writeUint8(value_v__iter);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a EffectBytes value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: EffectBytes): number {
    let size = 0;
    // v: bytes (kind: length_prefixed)
    size += value.v.length;
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class EffectBytesDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): EffectBytesOutput {
    const value: any = {};

    value.v = [];
    const v_length = this.readUint32("little_endian");
    for (let i = 0; i < v_length; i++) {
      let v__iter: any;
      v__iter = this.readUint8();
      value.v.push(v__iter);
    }
    return value;
  }
}

/**
 * A failed host call (doc 65 §4.2): its error class (mahina's system.ErrorClass: not_found=1, permission_denied=2, exists=3, is_a_directory=4, not_utf8=5, other=6). The message is rebuilt from the class and the program's own arguments, so it replays identically on any machine.
 */
export interface HostFailInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  class: number;
}

/**
 * A failed host call (doc 65 §4.2): its error class (mahina's system.ErrorClass: not_found=1, permission_denied=2, exists=3, is_a_directory=4, not_utf8=5, other=6). The message is rebuilt from the class and the program's own arguments, so it replays identically on any machine.
 */
export interface HostFailOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  class: number;
}

export type HostFail = HostFailOutput;

export class HostFailEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: HostFailInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.class);
    return this.finish();
  }

  /**
   * Calculate the encoded size of a HostFail value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: HostFail): number {
    return 1; // class
  }
}

export class HostFailDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): HostFailOutput {
    const value: any = {};

    value.class = this.readUint8();
    return value;
  }
}

/**
 * One recorded nondeterministic INPUT: the host effect that produced it and what it returned. `kind` mirrors mahina's function.EffectKind enum (clock=0, random_seed=1, getenv=2, file_read=5, unicode_version=6, file_open=7, file_read_op=8, file_write=9, file_seek=10, file_control=11, fs_mutate=12, fs_tmpname=13, wall_clock=14, local_zone=15, io_error_mode=16, aio_complete=17, aio_result=18, environ=19, proc_run=20, getcwd=21, host=22 (session-only), file_exists=23; 3 and 4 are retired). The log is consumed in call order on replay; kind + result fully describe each entry (effect args are re-supplied by re-executing the same instruction stream). `result` is an EffectResult — scalars, inline string bytes, inline byte-array bytes, or a host failure class, never a heap_ref.
 */
export interface EffectInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  kind: number;
  /**
   * An effect's recorded result. Its OWN tag space (deliberately NOT a Value.Tag mirror like SnapValue): scalars plus an inline string, never a heap_ref. A standalone effect log has no idmap, so a string result (getenv/file_read) is carried as inline length-prefixed bytes (ConstString) and re-interned on replay; tables/closures are never effect results. Doc 65 adds the bytes of a `b`-mode read (EffectBytes, rebuilt into a fresh byte array on replay) and a failed host call (HostFail, its error class). Trace execution events (ExecEvent) carry only tags 0-4. tag: nil=0, bool=1, int=2, float=3, string=4, bytes=5, fail=6.
   */
  result: EffectResultInput;
}

/**
 * One recorded nondeterministic INPUT: the host effect that produced it and what it returned. `kind` mirrors mahina's function.EffectKind enum (clock=0, random_seed=1, getenv=2, file_read=5, unicode_version=6, file_open=7, file_read_op=8, file_write=9, file_seek=10, file_control=11, fs_mutate=12, fs_tmpname=13, wall_clock=14, local_zone=15, io_error_mode=16, aio_complete=17, aio_result=18, environ=19, proc_run=20, getcwd=21, host=22 (session-only), file_exists=23; 3 and 4 are retired). The log is consumed in call order on replay; kind + result fully describe each entry (effect args are re-supplied by re-executing the same instruction stream). `result` is an EffectResult — scalars, inline string bytes, inline byte-array bytes, or a host failure class, never a heap_ref.
 */
export interface EffectOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  kind: number;
  /**
   * An effect's recorded result. Its OWN tag space (deliberately NOT a Value.Tag mirror like SnapValue): scalars plus an inline string, never a heap_ref. A standalone effect log has no idmap, so a string result (getenv/file_read) is carried as inline length-prefixed bytes (ConstString) and re-interned on replay; tables/closures are never effect results. Doc 65 adds the bytes of a `b`-mode read (EffectBytes, rebuilt into a fresh byte array on replay) and a failed host call (HostFail, its error class). Trace execution events (ExecEvent) carry only tags 0-4. tag: nil=0, bool=1, int=2, float=3, string=4, bytes=5, fail=6.
   */
  result: EffectResultOutput;
}

export type Effect = EffectOutput;

export class EffectEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: EffectInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.kind);
    const encoder_result = new EffectResultEncoder();
    const encoded_result = encoder_result.encode(value.result);
    for (const byte of encoded_result) {
      this.writeUint8(byte);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a Effect value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: Effect): number {
    let size = 0;
    size += 1; // kind
    // result: custom type (EffectResult)
    const result_encoder = new EffectResultEncoder();
    size += result_encoder.calculateSize(value.result);
    return size;
  }
}

export class EffectDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): EffectOutput {
    const value: any = {};

    value.kind = this.readUint8();
    value.result = {};
    value.result.tag = this.readUint8();
    if (value.result.tag === 0) {
      const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), value.result);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.result.body = { type: 'ConstNil', value: payload };
    }
    else if (value.result.tag === 1) {
      const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), value.result);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.result.body = { type: 'ConstBool', value: payload };
    }
    else if (value.result.tag === 2) {
      const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), value.result);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.result.body = { type: 'ConstInt', value: payload };
    }
    else if (value.result.tag === 3) {
      const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), value.result);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.result.body = { type: 'ConstFloat', value: payload };
    }
    else if (value.result.tag === 4) {
      const decoder = new ConstStringDecoder(this.bytes.slice(this.byteOffset), value.result);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.result.body = { type: 'ConstString', value: payload };
    }
    else if (value.result.tag === 5) {
      const decoder = new EffectBytesDecoder(this.bytes.slice(this.byteOffset), value.result);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.result.body = { type: 'EffectBytes', value: payload };
    }
    else if (value.result.tag === 6) {
      const decoder = new HostFailDecoder(this.bytes.slice(this.byteOffset), value.result);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.result.body = { type: 'HostFail', value: payload };
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${value.result.tag}`);
    }
    return value;
  }
}

/**
 * The top-level effect-log artifact (F2d, doc 92 §5.5): the ordered list of recorded nondeterministic inputs for one run, plus the VM's package map (`pkg_map`, placed after `effects` so byte 4 remains `effects.length`). Its own `version` word — a third record family sharing the binschema encoding with the trace and keyframe artifacts, never fused (docs/design/04 'two artifacts, one substrate'). Replay restores a keyframe and feeds these back in order so re-execution past an effect is reproducible.
 */
export interface EffectFileInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  version: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  effects: EffectInput[];
  /**
   * Doc 92 §5.5: the VM's immutable package graph, carried in both EffectFile and Keyframe so replay resolves require() without reading mahina.toml, mahina-packages.lock, or the packages folder.
   */
  pkg_map: PkgMapInput;
}

/**
 * The top-level effect-log artifact (F2d, doc 92 §5.5): the ordered list of recorded nondeterministic inputs for one run, plus the VM's package map (`pkg_map`, placed after `effects` so byte 4 remains `effects.length`). Its own `version` word — a third record family sharing the binschema encoding with the trace and keyframe artifacts, never fused (docs/design/04 'two artifacts, one substrate'). Replay restores a keyframe and feeds these back in order so re-execution past an effect is reproducible.
 */
export interface EffectFileOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  version: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  effects: EffectOutput[];
  /**
   * Doc 92 §5.5: the VM's immutable package graph, carried in both EffectFile and Keyframe so replay resolves require() without reading mahina.toml, mahina-packages.lock, or the packages folder.
   */
  pkg_map: PkgMapOutput;
}

export type EffectFile = EffectFileOutput;

export class EffectFileEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: EffectFileInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.version, "little_endian");
    this.writeUint32(value.effects.length, "little_endian");
    for (let value_effects__iter_index = 0; value_effects__iter_index < value.effects.length; value_effects__iter_index++) {
      const value_effects__iter = value.effects[value_effects__iter_index];
      const encoder_value_effects__iter = new EffectEncoder();
      const encoded_value_effects__iter = encoder_value_effects__iter.encode(value_effects__iter);
      for (const byte of encoded_value_effects__iter) {
        this.writeUint8(byte);
      }
    }
    const encoder_pkg_map = new PkgMapEncoder();
    const encoded_pkg_map = encoder_pkg_map.encode(value.pkg_map);
    for (const byte of encoded_pkg_map) {
      this.writeUint8(byte);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a EffectFile value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: EffectFile): number {
    let size = 0;
    size += 4; // version
    // effects: array (kind: length_prefixed)
    for (const item of value.effects) {
      const effects_itemEncoder = new EffectEncoder();
      size += effects_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    // pkg_map: custom type (PkgMap)
    const pkg_map_encoder = new PkgMapEncoder();
    size += pkg_map_encoder.calculateSize(value.pkg_map);
    return size;
  }
}

export class EffectFileDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): EffectFileOutput {
    const value: any = {};

    value.version = this.readUint32("little_endian");
    value.effects = [];
    const effects_length = this.readUint32("little_endian");
    for (let i = 0; i < effects_length; i++) {
      let effects__iter: any;
      effects__iter = {};
      effects__iter.kind = this.readUint8();
      effects__iter.result = {};
      effects__iter.result.tag = this.readUint8();
      if (effects__iter.result.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), effects__iter.result);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        effects__iter.result.body = { type: 'ConstNil', value: payload };
      }
      else if (effects__iter.result.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), effects__iter.result);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        effects__iter.result.body = { type: 'ConstBool', value: payload };
      }
      else if (effects__iter.result.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), effects__iter.result);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        effects__iter.result.body = { type: 'ConstInt', value: payload };
      }
      else if (effects__iter.result.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), effects__iter.result);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        effects__iter.result.body = { type: 'ConstFloat', value: payload };
      }
      else if (effects__iter.result.tag === 4) {
        const decoder = new ConstStringDecoder(this.bytes.slice(this.byteOffset), effects__iter.result);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        effects__iter.result.body = { type: 'ConstString', value: payload };
      }
      else if (effects__iter.result.tag === 5) {
        const decoder = new EffectBytesDecoder(this.bytes.slice(this.byteOffset), effects__iter.result);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        effects__iter.result.body = { type: 'EffectBytes', value: payload };
      }
      else if (effects__iter.result.tag === 6) {
        const decoder = new HostFailDecoder(this.bytes.slice(this.byteOffset), effects__iter.result);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        effects__iter.result.body = { type: 'HostFail', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${effects__iter.result.tag}`);
      }
      value.effects.push(effects__iter);
    }
    value.pkg_map = {};
    value.pkg_map.has_project_root = this.readUint8();
    value.pkg_map.owners = [];
    const pkg_map_owners_length = this.readUint32("little_endian");
    for (let i = 0; i < pkg_map_owners_length; i++) {
      let pkg_map_owners__iter: any;
      pkg_map_owners__iter = {};
      pkg_map_owners__iter.kind = this.readUint8();
      pkg_map_owners__iter.key_prefix = [];
      const pkg_map_owners__iter_key_prefix_length = this.readUint32("little_endian");
      for (let i = 0; i < pkg_map_owners__iter_key_prefix_length; i++) {
        let pkg_map_owners__iter_key_prefix__iter: any;
        pkg_map_owners__iter_key_prefix__iter = this.readUint8();
        pkg_map_owners__iter.key_prefix.push(pkg_map_owners__iter_key_prefix__iter);
      }
      pkg_map_owners__iter.shown_prefix = [];
      const pkg_map_owners__iter_shown_prefix_length = this.readUint32("little_endian");
      for (let i = 0; i < pkg_map_owners__iter_shown_prefix_length; i++) {
        let pkg_map_owners__iter_shown_prefix__iter: any;
        pkg_map_owners__iter_shown_prefix__iter = this.readUint8();
        pkg_map_owners__iter.shown_prefix.push(pkg_map_owners__iter_shown_prefix__iter);
      }
      pkg_map_owners__iter.deps = [];
      const pkg_map_owners__iter_deps_length = this.readUint32("little_endian");
      for (let i = 0; i < pkg_map_owners__iter_deps_length; i++) {
        let pkg_map_owners__iter_deps__iter: any;
        pkg_map_owners__iter_deps__iter = {};
        pkg_map_owners__iter_deps__iter.key = [];
        const pkg_map_owners__iter_deps__iter_key_length = this.readUint32("little_endian");
        for (let i = 0; i < pkg_map_owners__iter_deps__iter_key_length; i++) {
          let pkg_map_owners__iter_deps__iter_key__iter: any;
          pkg_map_owners__iter_deps__iter_key__iter = this.readUint8();
          pkg_map_owners__iter_deps__iter.key.push(pkg_map_owners__iter_deps__iter_key__iter);
        }
        pkg_map_owners__iter_deps__iter.owner = this.readUint32("little_endian");
        pkg_map_owners__iter.deps.push(pkg_map_owners__iter_deps__iter);
      }
      value.pkg_map.owners.push(pkg_map_owners__iter);
    }
    return value;
  }
}

/**
 * One event in a trace entry's execution stream (the viz iteration animation). `kind`: value=0 (a non-guard IR instruction produced `value`; `ref` = its SSA index), guard_pass=1 (a guard survived; `value` = the checked operand), commit=2 (a loop back-edge closed; `ref`/`value` unused), exit=3 (the entry side-exited at IR `ref`; terminal; `value` = the failing guard's operand or nil for an arith error). `value` reuses EffectResult — trace values are scalars at this phase (no heap/table IR ops; those abort tracing), so the self-contained scalar-or-inline-string encoding fits exactly.
 */
export interface ExecEventInput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  kind: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  ref: number;
  /**
   * An effect's recorded result. Its OWN tag space (deliberately NOT a Value.Tag mirror like SnapValue): scalars plus an inline string, never a heap_ref. A standalone effect log has no idmap, so a string result (getenv/file_read) is carried as inline length-prefixed bytes (ConstString) and re-interned on replay; tables/closures are never effect results. Doc 65 adds the bytes of a `b`-mode read (EffectBytes, rebuilt into a fresh byte array on replay) and a failed host call (HostFail, its error class). Trace execution events (ExecEvent) carry only tags 0-4. tag: nil=0, bool=1, int=2, float=3, string=4, bytes=5, fail=6.
   */
  value: EffectResultInput;
}

/**
 * One event in a trace entry's execution stream (the viz iteration animation). `kind`: value=0 (a non-guard IR instruction produced `value`; `ref` = its SSA index), guard_pass=1 (a guard survived; `value` = the checked operand), commit=2 (a loop back-edge closed; `ref`/`value` unused), exit=3 (the entry side-exited at IR `ref`; terminal; `value` = the failing guard's operand or nil for an arith error). `value` reuses EffectResult — trace values are scalars at this phase (no heap/table IR ops; those abort tracing), so the self-contained scalar-or-inline-string encoding fits exactly.
 */
export interface ExecEventOutput {
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  kind: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  ref: number;
  /**
   * An effect's recorded result. Its OWN tag space (deliberately NOT a Value.Tag mirror like SnapValue): scalars plus an inline string, never a heap_ref. A standalone effect log has no idmap, so a string result (getenv/file_read) is carried as inline length-prefixed bytes (ConstString) and re-interned on replay; tables/closures are never effect results. Doc 65 adds the bytes of a `b`-mode read (EffectBytes, rebuilt into a fresh byte array on replay) and a failed host call (HostFail, its error class). Trace execution events (ExecEvent) carry only tags 0-4. tag: nil=0, bool=1, int=2, float=3, string=4, bytes=5, fail=6.
   */
  value: EffectResultOutput;
}

export type ExecEvent = ExecEventOutput;

export class ExecEventEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: ExecEventInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint8(value.kind);
    this.writeUint32(value.ref, "little_endian");
    const encoder_value = new EffectResultEncoder();
    const encoded_value = encoder_value.encode(value.value);
    for (const byte of encoded_value) {
      this.writeUint8(byte);
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a ExecEvent value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: ExecEvent): number {
    let size = 0;
    size += 5; // kind + ref
    // value: custom type (EffectResult)
    const value_encoder = new EffectResultEncoder();
    size += value_encoder.calculateSize(value.value);
    return size;
  }
}

export class ExecEventDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): ExecEventOutput {
    const value: any = {};

    value.kind = this.readUint8();
    value.ref = this.readUint32("little_endian");
    value.value = {};
    value.value.tag = this.readUint8();
    if (value.value.tag === 0) {
      const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'ConstNil', value: payload };
    }
    else if (value.value.tag === 1) {
      const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'ConstBool', value: payload };
    }
    else if (value.value.tag === 2) {
      const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'ConstInt', value: payload };
    }
    else if (value.value.tag === 3) {
      const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'ConstFloat', value: payload };
    }
    else if (value.value.tag === 4) {
      const decoder = new ConstStringDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'ConstString', value: payload };
    }
    else if (value.value.tag === 5) {
      const decoder = new EffectBytesDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'EffectBytes', value: payload };
    }
    else if (value.value.tag === 6) {
      const decoder = new HostFailDecoder(this.bytes.slice(this.byteOffset), value.value);
      const payload = decoder.decode();
      this.byteOffset += decoder.byteOffset;
      value.value.body = { type: 'HostFail', value: payload };
    } else {
      throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${value.value.tag}`);
    }
    return value;
  }
}

/**
 * One trace entry = one IR-interpreter execute() call (an 'exit ramp'): the iterations it spun and the side-exit that ended it. `iterations` is the executor's yield (accurate even when `capped`). `exit_ref` = the faulting IR instruction; `exit_kind`: guard=0 / arith=1 / clean=2. `capped` = the per-entry `events` detail was truncated at the iteration cap (the terminal `exit` event is still present).
 */
export interface TraceEntryInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  iterations: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  exit_ref: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  exit_kind: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  capped: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  events: ExecEventInput[];
}

/**
 * One trace entry = one IR-interpreter execute() call (an 'exit ramp'): the iterations it spun and the side-exit that ended it. `iterations` is the executor's yield (accurate even when `capped`). `exit_ref` = the faulting IR instruction; `exit_kind`: guard=0 / arith=1 / clean=2. `capped` = the per-entry `events` detail was truncated at the iteration cap (the terminal `exit` event is still present).
 */
export interface TraceEntryOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  iterations: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  exit_ref: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  exit_kind: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  capped: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  events: ExecEventOutput[];
}

export type TraceEntry = TraceEntryOutput;

export class TraceEntryEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: TraceEntryInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.iterations, "little_endian");
    this.writeUint32(value.exit_ref, "little_endian");
    this.writeUint8(value.exit_kind);
    this.writeUint8(value.capped);
    this.writeUint32(value.events.length, "little_endian");
    for (let value_events__iter_index = 0; value_events__iter_index < value.events.length; value_events__iter_index++) {
      const value_events__iter = value.events[value_events__iter_index];
      const encoder_value_events__iter = new ExecEventEncoder();
      const encoded_value_events__iter = encoder_value_events__iter.encode(value_events__iter);
      for (const byte of encoded_value_events__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a TraceEntry value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: TraceEntry): number {
    let size = 0;
    size += 10; // iterations + exit_ref + exit_kind + capped
    // events: array (kind: length_prefixed)
    for (const item of value.events) {
      const events_itemEncoder = new ExecEventEncoder();
      size += events_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class TraceEntryDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): TraceEntryOutput {
    const value: any = {};

    value.iterations = this.readUint32("little_endian");
    value.exit_ref = this.readUint32("little_endian");
    value.exit_kind = this.readUint8();
    value.capped = this.readUint8();
    value.events = [];
    const events_length = this.readUint32("little_endian");
    for (let i = 0; i < events_length; i++) {
      let events__iter: any;
      events__iter = {};
      events__iter.kind = this.readUint8();
      events__iter.ref = this.readUint32("little_endian");
      events__iter.value = {};
      events__iter.value.tag = this.readUint8();
      if (events__iter.value.tag === 0) {
        const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), events__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        events__iter.value.body = { type: 'ConstNil', value: payload };
      }
      else if (events__iter.value.tag === 1) {
        const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), events__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        events__iter.value.body = { type: 'ConstBool', value: payload };
      }
      else if (events__iter.value.tag === 2) {
        const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), events__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        events__iter.value.body = { type: 'ConstInt', value: payload };
      }
      else if (events__iter.value.tag === 3) {
        const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), events__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        events__iter.value.body = { type: 'ConstFloat', value: payload };
      }
      else if (events__iter.value.tag === 4) {
        const decoder = new ConstStringDecoder(this.bytes.slice(this.byteOffset), events__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        events__iter.value.body = { type: 'ConstString', value: payload };
      }
      else if (events__iter.value.tag === 5) {
        const decoder = new EffectBytesDecoder(this.bytes.slice(this.byteOffset), events__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        events__iter.value.body = { type: 'EffectBytes', value: payload };
      }
      else if (events__iter.value.tag === 6) {
        const decoder = new HostFailDecoder(this.bytes.slice(this.byteOffset), events__iter.value);
        const payload = decoder.decode();
        this.byteOffset += decoder.byteOffset;
        events__iter.value.body = { type: 'HostFail', value: payload };
      } else {
        throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${events__iter.value.tag}`);
      }
      value.events.push(events__iter);
    }
    return value;
  }
}

/**
 * All recorded entries (exit ramps) for one cached trace, keyed by `trace_id` — the trace's stable `Trace.id`, matching `Trace.id` in the trace file (a retired trace's log is dropped with it). `entries_capped` = the entry cap was hit and further entries were not recorded.
 */
export interface TraceExecLogInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  trace_id: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  entries_capped: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  entries: TraceEntryInput[];
}

/**
 * All recorded entries (exit ramps) for one cached trace, keyed by `trace_id` — the trace's stable `Trace.id`, matching `Trace.id` in the trace file (a retired trace's log is dropped with it). `entries_capped` = the entry cap was hit and further entries were not recorded.
 */
export interface TraceExecLogOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  trace_id: number;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  entries_capped: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  entries: TraceEntryOutput[];
}

export type TraceExecLog = TraceExecLogOutput;

export class TraceExecLogEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: TraceExecLogInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.trace_id, "little_endian");
    this.writeUint8(value.entries_capped);
    this.writeUint32(value.entries.length, "little_endian");
    for (let value_entries__iter_index = 0; value_entries__iter_index < value.entries.length; value_entries__iter_index++) {
      const value_entries__iter = value.entries[value_entries__iter_index];
      const encoder_value_entries__iter = new TraceEntryEncoder();
      const encoded_value_entries__iter = encoder_value_entries__iter.encode(value_entries__iter);
      for (const byte of encoded_value_entries__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a TraceExecLog value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: TraceExecLog): number {
    let size = 0;
    size += 5; // trace_id + entries_capped
    // entries: array (kind: length_prefixed)
    for (const item of value.entries) {
      const entries_itemEncoder = new TraceEntryEncoder();
      size += entries_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class TraceExecLogDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): TraceExecLogOutput {
    const value: any = {};

    value.trace_id = this.readUint32("little_endian");
    value.entries_capped = this.readUint8();
    value.entries = [];
    const entries_length = this.readUint32("little_endian");
    for (let i = 0; i < entries_length; i++) {
      let entries__iter: any;
      entries__iter = {};
      entries__iter.iterations = this.readUint32("little_endian");
      entries__iter.exit_ref = this.readUint32("little_endian");
      entries__iter.exit_kind = this.readUint8();
      entries__iter.capped = this.readUint8();
      entries__iter.events = [];
      const entries__iter_events_length = this.readUint32("little_endian");
      for (let i = 0; i < entries__iter_events_length; i++) {
        let entries__iter_events__iter: any;
        entries__iter_events__iter = {};
        entries__iter_events__iter.kind = this.readUint8();
        entries__iter_events__iter.ref = this.readUint32("little_endian");
        entries__iter_events__iter.value = {};
        entries__iter_events__iter.value.tag = this.readUint8();
        if (entries__iter_events__iter.value.tag === 0) {
          const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), entries__iter_events__iter.value);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          entries__iter_events__iter.value.body = { type: 'ConstNil', value: payload };
        }
        else if (entries__iter_events__iter.value.tag === 1) {
          const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), entries__iter_events__iter.value);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          entries__iter_events__iter.value.body = { type: 'ConstBool', value: payload };
        }
        else if (entries__iter_events__iter.value.tag === 2) {
          const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), entries__iter_events__iter.value);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          entries__iter_events__iter.value.body = { type: 'ConstInt', value: payload };
        }
        else if (entries__iter_events__iter.value.tag === 3) {
          const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), entries__iter_events__iter.value);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          entries__iter_events__iter.value.body = { type: 'ConstFloat', value: payload };
        }
        else if (entries__iter_events__iter.value.tag === 4) {
          const decoder = new ConstStringDecoder(this.bytes.slice(this.byteOffset), entries__iter_events__iter.value);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          entries__iter_events__iter.value.body = { type: 'ConstString', value: payload };
        }
        else if (entries__iter_events__iter.value.tag === 5) {
          const decoder = new EffectBytesDecoder(this.bytes.slice(this.byteOffset), entries__iter_events__iter.value);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          entries__iter_events__iter.value.body = { type: 'EffectBytes', value: payload };
        }
        else if (entries__iter_events__iter.value.tag === 6) {
          const decoder = new HostFailDecoder(this.bytes.slice(this.byteOffset), entries__iter_events__iter.value);
          const payload = decoder.decode();
          this.byteOffset += decoder.byteOffset;
          entries__iter_events__iter.value.body = { type: 'HostFail', value: payload };
        } else {
          throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${entries__iter_events__iter.value.tag}`);
        }
        entries__iter.events.push(entries__iter_events__iter);
      }
      value.entries.push(entries__iter);
    }
    return value;
  }
}

/**
 * The top-level trace execution-log artifact (the JIT-trace iteration animation): per-trace execution logs for one run. Its own `version` word — a FOURTH record family sharing the binschema encoding with the trace/keyframe/effect artifacts, never fused (docs/design/04 'two artifacts, one substrate', now four). Unlike the effect log it is an *observation* log, not a replay input — nothing feeds it back; the visualizer animates it.
 */
export interface ExecLogFileInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  version: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  logs: TraceExecLogInput[];
}

/**
 * The top-level trace execution-log artifact (the JIT-trace iteration animation): per-trace execution logs for one run. Its own `version` word — a FOURTH record family sharing the binschema encoding with the trace/keyframe/effect artifacts, never fused (docs/design/04 'two artifacts, one substrate', now four). Unlike the effect log it is an *observation* log, not a replay input — nothing feeds it back; the visualizer animates it.
 */
export interface ExecLogFileOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  version: number;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  logs: TraceExecLogOutput[];
}

export type ExecLogFile = ExecLogFileOutput;

export class ExecLogFileEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: ExecLogFileInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.version, "little_endian");
    this.writeUint32(value.logs.length, "little_endian");
    for (let value_logs__iter_index = 0; value_logs__iter_index < value.logs.length; value_logs__iter_index++) {
      const value_logs__iter = value.logs[value_logs__iter_index];
      const encoder_value_logs__iter = new TraceExecLogEncoder();
      const encoded_value_logs__iter = encoder_value_logs__iter.encode(value_logs__iter);
      for (const byte of encoded_value_logs__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a ExecLogFile value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: ExecLogFile): number {
    let size = 0;
    size += 4; // version
    // logs: array (kind: length_prefixed)
    for (const item of value.logs) {
      const logs_itemEncoder = new TraceExecLogEncoder();
      size += logs_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class ExecLogFileDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): ExecLogFileOutput {
    const value: any = {};

    value.version = this.readUint32("little_endian");
    value.logs = [];
    const logs_length = this.readUint32("little_endian");
    for (let i = 0; i < logs_length; i++) {
      let logs__iter: any;
      logs__iter = {};
      logs__iter.trace_id = this.readUint32("little_endian");
      logs__iter.entries_capped = this.readUint8();
      logs__iter.entries = [];
      const logs__iter_entries_length = this.readUint32("little_endian");
      for (let i = 0; i < logs__iter_entries_length; i++) {
        let logs__iter_entries__iter: any;
        logs__iter_entries__iter = {};
        logs__iter_entries__iter.iterations = this.readUint32("little_endian");
        logs__iter_entries__iter.exit_ref = this.readUint32("little_endian");
        logs__iter_entries__iter.exit_kind = this.readUint8();
        logs__iter_entries__iter.capped = this.readUint8();
        logs__iter_entries__iter.events = [];
        const logs__iter_entries__iter_events_length = this.readUint32("little_endian");
        for (let i = 0; i < logs__iter_entries__iter_events_length; i++) {
          let logs__iter_entries__iter_events__iter: any;
          logs__iter_entries__iter_events__iter = {};
          logs__iter_entries__iter_events__iter.kind = this.readUint8();
          logs__iter_entries__iter_events__iter.ref = this.readUint32("little_endian");
          logs__iter_entries__iter_events__iter.value = {};
          logs__iter_entries__iter_events__iter.value.tag = this.readUint8();
          if (logs__iter_entries__iter_events__iter.value.tag === 0) {
            const decoder = new ConstNilDecoder(this.bytes.slice(this.byteOffset), logs__iter_entries__iter_events__iter.value);
            const payload = decoder.decode();
            this.byteOffset += decoder.byteOffset;
            logs__iter_entries__iter_events__iter.value.body = { type: 'ConstNil', value: payload };
          }
          else if (logs__iter_entries__iter_events__iter.value.tag === 1) {
            const decoder = new ConstBoolDecoder(this.bytes.slice(this.byteOffset), logs__iter_entries__iter_events__iter.value);
            const payload = decoder.decode();
            this.byteOffset += decoder.byteOffset;
            logs__iter_entries__iter_events__iter.value.body = { type: 'ConstBool', value: payload };
          }
          else if (logs__iter_entries__iter_events__iter.value.tag === 2) {
            const decoder = new ConstIntDecoder(this.bytes.slice(this.byteOffset), logs__iter_entries__iter_events__iter.value);
            const payload = decoder.decode();
            this.byteOffset += decoder.byteOffset;
            logs__iter_entries__iter_events__iter.value.body = { type: 'ConstInt', value: payload };
          }
          else if (logs__iter_entries__iter_events__iter.value.tag === 3) {
            const decoder = new ConstFloatDecoder(this.bytes.slice(this.byteOffset), logs__iter_entries__iter_events__iter.value);
            const payload = decoder.decode();
            this.byteOffset += decoder.byteOffset;
            logs__iter_entries__iter_events__iter.value.body = { type: 'ConstFloat', value: payload };
          }
          else if (logs__iter_entries__iter_events__iter.value.tag === 4) {
            const decoder = new ConstStringDecoder(this.bytes.slice(this.byteOffset), logs__iter_entries__iter_events__iter.value);
            const payload = decoder.decode();
            this.byteOffset += decoder.byteOffset;
            logs__iter_entries__iter_events__iter.value.body = { type: 'ConstString', value: payload };
          }
          else if (logs__iter_entries__iter_events__iter.value.tag === 5) {
            const decoder = new EffectBytesDecoder(this.bytes.slice(this.byteOffset), logs__iter_entries__iter_events__iter.value);
            const payload = decoder.decode();
            this.byteOffset += decoder.byteOffset;
            logs__iter_entries__iter_events__iter.value.body = { type: 'EffectBytes', value: payload };
          }
          else if (logs__iter_entries__iter_events__iter.value.tag === 6) {
            const decoder = new HostFailDecoder(this.bytes.slice(this.byteOffset), logs__iter_entries__iter_events__iter.value);
            const payload = decoder.decode();
            this.byteOffset += decoder.byteOffset;
            logs__iter_entries__iter_events__iter.value.body = { type: 'HostFail', value: payload };
          } else {
            throw new BinSchemaError(ErrorCode.INVALID_VARIANT, `Unknown discriminator value: ${logs__iter_entries__iter_events__iter.value.tag}`);
          }
          logs__iter_entries__iter.events.push(logs__iter_entries__iter_events__iter);
        }
        logs__iter.entries.push(logs__iter_entries__iter);
      }
      value.logs.push(logs__iter);
    }
    return value;
  }
}

/**
 * The raw JIT event counters (TraceState, src/trace.zig), mirroring the '--jit-stats' event-counter block. Always live regardless of the coverage gate — they cost nothing on the hot path. link arm/fuse/disarm track the native chaining machinery; the *link_exits/*follow* pairs count exit-chaining hops; prime_side_* the coherent-state-chaining source arming.
 */
export interface JitCountersInput {
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  entries: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_link_arms: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_source_link_arms: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_loopdone_link_arms: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_source_link_fused: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_loopdone_link_fused: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_link_disarms: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_link_exits: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_link_follow_count: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  link_ir_exits: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  link_follow_count: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  prime_side_arms: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  prime_side_chain_follows: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  tier0_outer_body_entries: bigint;
}

/**
 * The raw JIT event counters (TraceState, src/trace.zig), mirroring the '--jit-stats' event-counter block. Always live regardless of the coverage gate — they cost nothing on the hot path. link arm/fuse/disarm track the native chaining machinery; the *link_exits/*follow* pairs count exit-chaining hops; prime_side_* the coherent-state-chaining source arming.
 */
export interface JitCountersOutput {
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  entries: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_link_arms: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_source_link_arms: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_loopdone_link_arms: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_source_link_fused: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_loopdone_link_fused: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_link_disarms: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_link_exits: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  native_link_follow_count: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  link_ir_exits: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  link_follow_count: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  prime_side_arms: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  prime_side_chain_follows: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  tier0_outer_body_entries: bigint;
}

export type JitCounters = JitCountersOutput;

export class JitCountersEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: JitCountersInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint64(value.entries, "little_endian");
    this.writeUint64(value.native_link_arms, "little_endian");
    this.writeUint64(value.native_source_link_arms, "little_endian");
    this.writeUint64(value.native_loopdone_link_arms, "little_endian");
    this.writeUint64(value.native_source_link_fused, "little_endian");
    this.writeUint64(value.native_loopdone_link_fused, "little_endian");
    this.writeUint64(value.native_link_disarms, "little_endian");
    this.writeUint64(value.native_link_exits, "little_endian");
    this.writeUint64(value.native_link_follow_count, "little_endian");
    this.writeUint64(value.link_ir_exits, "little_endian");
    this.writeUint64(value.link_follow_count, "little_endian");
    this.writeUint64(value.prime_side_arms, "little_endian");
    this.writeUint64(value.prime_side_chain_follows, "little_endian");
    this.writeUint64(value.tier0_outer_body_entries, "little_endian");
    return this.finish();
  }

  /**
   * Calculate the encoded size of a JitCounters value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: JitCounters): number {
    return 112; // entries + native_link_arms + native_source_link_arms + native_loopdone_link_arms + native_source_link_fused + native_loopdone_link_fused + native_link_disarms + native_link_exits + native_link_follow_count + link_ir_exits + link_follow_count + prime_side_arms + prime_side_chain_follows + tier0_outer_body_entries
  }
}

export class JitCountersDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): JitCountersOutput {
    const value: any = {};

    value.entries = this.readUint64("little_endian");
    value.native_link_arms = this.readUint64("little_endian");
    value.native_source_link_arms = this.readUint64("little_endian");
    value.native_loopdone_link_arms = this.readUint64("little_endian");
    value.native_source_link_fused = this.readUint64("little_endian");
    value.native_loopdone_link_fused = this.readUint64("little_endian");
    value.native_link_disarms = this.readUint64("little_endian");
    value.native_link_exits = this.readUint64("little_endian");
    value.native_link_follow_count = this.readUint64("little_endian");
    value.link_ir_exits = this.readUint64("little_endian");
    value.link_follow_count = this.readUint64("little_endian");
    value.prime_side_arms = this.readUint64("little_endian");
    value.prime_side_chain_follows = this.readUint64("little_endian");
    value.tier0_outer_body_entries = this.readUint64("little_endian");
    return value;
  }
}

/**
 * Per-loop-header JIT execution coverage (AnchorCoverage, src/trace.zig), keyed by the anchor's stable proto id (never the *const Proto pointer) plus loop-header pc. `traced_iters`/`interp_iters` are back-edge counts (ran-as-trace vs fell-back-to-tier-0); `traced_cycles`/`interp_cycles` are the per-hop TSC attribution (0 on a target without rdtsc). `fallback_iters` is the part of `interp_iters` taken after a trace existed here (the rest is warm-up before the trace was committed), so `fallback_iters` vs `traced_iters` says whether the loop ran native once it could. `has_trace` = a compiled trace exists at this anchor — so an anchor with has_trace=1 and traced_iters=0 is the smell: it has a trace but ran fully interpreted.
 */
export interface CoverageAnchorInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  proto_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  pc: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  traced_iters: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  interp_iters: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  fallback_iters: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  traced_cycles: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  interp_cycles: bigint;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  has_trace: number;
}

/**
 * Per-loop-header JIT execution coverage (AnchorCoverage, src/trace.zig), keyed by the anchor's stable proto id (never the *const Proto pointer) plus loop-header pc. `traced_iters`/`interp_iters` are back-edge counts (ran-as-trace vs fell-back-to-tier-0); `traced_cycles`/`interp_cycles` are the per-hop TSC attribution (0 on a target without rdtsc). `fallback_iters` is the part of `interp_iters` taken after a trace existed here (the rest is warm-up before the trace was committed), so `fallback_iters` vs `traced_iters` says whether the loop ran native once it could. `has_trace` = a compiled trace exists at this anchor — so an anchor with has_trace=1 and traced_iters=0 is the smell: it has a trace but ran fully interpreted.
 */
export interface CoverageAnchorOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  proto_id: number;
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  pc: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  traced_iters: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  interp_iters: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  fallback_iters: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  traced_cycles: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  interp_cycles: bigint;
  /**
   * 8-bit Unsigned Integer
   * Fixed-width 8-bit unsigned integer (0-255). Single byte, no endianness concerns.
   */
  has_trace: number;
}

export type CoverageAnchor = CoverageAnchorOutput;

export class CoverageAnchorEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: CoverageAnchorInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.proto_id, "little_endian");
    this.writeUint32(value.pc, "little_endian");
    this.writeUint64(value.traced_iters, "little_endian");
    this.writeUint64(value.interp_iters, "little_endian");
    this.writeUint64(value.fallback_iters, "little_endian");
    this.writeUint64(value.traced_cycles, "little_endian");
    this.writeUint64(value.interp_cycles, "little_endian");
    this.writeUint8(value.has_trace);
    return this.finish();
  }

  /**
   * Calculate the encoded size of a CoverageAnchor value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: CoverageAnchor): number {
    return 49; // proto_id + pc + traced_iters + interp_iters + fallback_iters + traced_cycles + interp_cycles + has_trace
  }
}

export class CoverageAnchorDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): CoverageAnchorOutput {
    const value: any = {};

    value.proto_id = this.readUint32("little_endian");
    value.pc = this.readUint32("little_endian");
    value.traced_iters = this.readUint64("little_endian");
    value.interp_iters = this.readUint64("little_endian");
    value.fallback_iters = this.readUint64("little_endian");
    value.traced_cycles = this.readUint64("little_endian");
    value.interp_cycles = this.readUint64("little_endian");
    value.has_trace = this.readUint8();
    return value;
  }
}

/**
 * The top-level JIT-coverage artifact (Phase 2): the aggregate native-vs-tier-0 execution split by iterations AND by TSC time, the raw event counters, and the per-anchor breakdown. Its own `version` word — a FIFTH record family sharing the binschema encoding, never fused (docs/design/04 'two artifacts, one substrate'). An *observation* artifact, not a replay input. `cycles_*`/`run_cycles` are 0 on a target without rdtsc (the wasm VM), in which case the visualizer shows time as n/a and weighs by iterations only. `anchors` is sorted (proto_id, pc) for a reproducible artifact.
 */
export interface CoverageFileInput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  version: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  iters_traced: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  iters_tier0_covered: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  iters_tier0_uncovered: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  cycles_traced: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  cycles_tier0_covered: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  cycles_tier0_uncovered: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  run_cycles: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  run_nanos: bigint;
  /**
   * The raw JIT event counters (TraceState, src/trace.zig), mirroring the '--jit-stats' event-counter block. Always live regardless of the coverage gate — they cost nothing on the hot path. link arm/fuse/disarm track the native chaining machinery; the *link_exits/*follow* pairs count exit-chaining hops; prime_side_* the coherent-state-chaining source arming.
   */
  counters: JitCountersInput;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  anchors: CoverageAnchorInput[];
}

/**
 * The top-level JIT-coverage artifact (Phase 2): the aggregate native-vs-tier-0 execution split by iterations AND by TSC time, the raw event counters, and the per-anchor breakdown. Its own `version` word — a FIFTH record family sharing the binschema encoding, never fused (docs/design/04 'two artifacts, one substrate'). An *observation* artifact, not a replay input. `cycles_*`/`run_cycles` are 0 on a target without rdtsc (the wasm VM), in which case the visualizer shows time as n/a and weighs by iterations only. `anchors` is sorted (proto_id, pc) for a reproducible artifact.
 */
export interface CoverageFileOutput {
  /**
   * 32-bit Unsigned Integer
   * Fixed-width 32-bit unsigned integer (0-4294967295). Respects endianness configuration.
   */
  version: number;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  iters_traced: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  iters_tier0_covered: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  iters_tier0_uncovered: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  cycles_traced: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  cycles_tier0_covered: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  cycles_tier0_uncovered: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  run_cycles: bigint;
  /**
   * 64-bit Unsigned Integer
   * Fixed-width 64-bit unsigned integer (0-18446744073709551615). Respects endianness configuration.
   */
  run_nanos: bigint;
  /**
   * The raw JIT event counters (TraceState, src/trace.zig), mirroring the '--jit-stats' event-counter block. Always live regardless of the coverage gate — they cost nothing on the hot path. link arm/fuse/disarm track the native chaining machinery; the *link_exits/*follow* pairs count exit-chaining hops; prime_side_* the coherent-state-chaining source arming.
   */
  counters: JitCountersOutput;
  /**
   * Array
   * Collection of elements of the same type. Supports fixed-length, length-prefixed, byte-length-prefixed, field-referenced, and null-terminated arrays.
   *
   * @remarks
   *
   * Array kind: length_prefixed
   * Length prefix type: uint32
   */
  anchors: CoverageAnchorOutput[];
}

export type CoverageFile = CoverageFileOutput;

export class CoverageFileEncoder extends BitStreamEncoder {
  private compressionDict: Map<string, number> = new Map();

  constructor() {
    super("lsb_first");
  }

  encode(value: CoverageFileInput): Uint8Array {
    // Reset compression dictionary for each encode
    this.compressionDict.clear();

    this.writeUint32(value.version, "little_endian");
    this.writeUint64(value.iters_traced, "little_endian");
    this.writeUint64(value.iters_tier0_covered, "little_endian");
    this.writeUint64(value.iters_tier0_uncovered, "little_endian");
    this.writeUint64(value.cycles_traced, "little_endian");
    this.writeUint64(value.cycles_tier0_covered, "little_endian");
    this.writeUint64(value.cycles_tier0_uncovered, "little_endian");
    this.writeUint64(value.run_cycles, "little_endian");
    this.writeUint64(value.run_nanos, "little_endian");
    const encoder_counters = new JitCountersEncoder();
    const encoded_counters = encoder_counters.encode(value.counters);
    for (const byte of encoded_counters) {
      this.writeUint8(byte);
    }
    this.writeUint32(value.anchors.length, "little_endian");
    for (let value_anchors__iter_index = 0; value_anchors__iter_index < value.anchors.length; value_anchors__iter_index++) {
      const value_anchors__iter = value.anchors[value_anchors__iter_index];
      const encoder_value_anchors__iter = new CoverageAnchorEncoder();
      const encoded_value_anchors__iter = encoder_value_anchors__iter.encode(value_anchors__iter);
      for (const byte of encoded_value_anchors__iter) {
        this.writeUint8(byte);
      }
    }
    return this.finish();
  }

  /**
   * Calculate the encoded size of a CoverageFile value.
   * Used for from_after_field computed lengths and buffer pre-allocation.
   */
  calculateSize(value: CoverageFile): number {
    let size = 0;
    size += 68; // version + iters_traced + iters_tier0_covered + iters_tier0_uncovered + cycles_traced + cycles_tier0_covered + cycles_tier0_uncovered + run_cycles + run_nanos
    // counters: custom type (JitCounters)
    const counters_encoder = new JitCountersEncoder();
    size += counters_encoder.calculateSize(value.counters);
    // anchors: array (kind: length_prefixed)
    for (const item of value.anchors) {
      const anchors_itemEncoder = new CoverageAnchorEncoder();
      size += anchors_itemEncoder.calculateSize(item);
    }
    size += 4; // length prefix (uint32)
    return size;
  }
}

export class CoverageFileDecoder extends SeekableBitStreamDecoder {
  constructor(input: Uint8Array | number[] | string, private context?: any) {
    const reader = createReader(input);
    super(reader, "lsb_first");
  }

  decode(): CoverageFileOutput {
    const value: any = {};

    value.version = this.readUint32("little_endian");
    value.iters_traced = this.readUint64("little_endian");
    value.iters_tier0_covered = this.readUint64("little_endian");
    value.iters_tier0_uncovered = this.readUint64("little_endian");
    value.cycles_traced = this.readUint64("little_endian");
    value.cycles_tier0_covered = this.readUint64("little_endian");
    value.cycles_tier0_uncovered = this.readUint64("little_endian");
    value.run_cycles = this.readUint64("little_endian");
    value.run_nanos = this.readUint64("little_endian");
    value.counters = {};
    value.counters.entries = this.readUint64("little_endian");
    value.counters.native_link_arms = this.readUint64("little_endian");
    value.counters.native_source_link_arms = this.readUint64("little_endian");
    value.counters.native_loopdone_link_arms = this.readUint64("little_endian");
    value.counters.native_source_link_fused = this.readUint64("little_endian");
    value.counters.native_loopdone_link_fused = this.readUint64("little_endian");
    value.counters.native_link_disarms = this.readUint64("little_endian");
    value.counters.native_link_exits = this.readUint64("little_endian");
    value.counters.native_link_follow_count = this.readUint64("little_endian");
    value.counters.link_ir_exits = this.readUint64("little_endian");
    value.counters.link_follow_count = this.readUint64("little_endian");
    value.counters.prime_side_arms = this.readUint64("little_endian");
    value.counters.prime_side_chain_follows = this.readUint64("little_endian");
    value.counters.tier0_outer_body_entries = this.readUint64("little_endian");
    value.anchors = [];
    const anchors_length = this.readUint32("little_endian");
    for (let i = 0; i < anchors_length; i++) {
      let anchors__iter: any;
      anchors__iter = {};
      anchors__iter.proto_id = this.readUint32("little_endian");
      anchors__iter.pc = this.readUint32("little_endian");
      anchors__iter.traced_iters = this.readUint64("little_endian");
      anchors__iter.interp_iters = this.readUint64("little_endian");
      anchors__iter.fallback_iters = this.readUint64("little_endian");
      anchors__iter.traced_cycles = this.readUint64("little_endian");
      anchors__iter.interp_cycles = this.readUint64("little_endian");
      anchors__iter.has_trace = this.readUint8();
      value.anchors.push(anchors__iter);
    }
    return value;
  }
}

