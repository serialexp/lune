# 94 — Compact `bytes`, SHA-256, lossy UTF-8, and `json.encode` — Design

Status: draft, not yet implemented
Owner: Bart
Last updated: 2026-12-28

## Implementation status

Tracking the gap between this design and what's on `master`. Decisions Q1–Q5 are
open for Bart/review; every phase lands in a shadow checkout behind `just test`,
`just hashgate`, `just embed-test`, `zig build wasm`, and `viz` tests.

### Done

- *(None yet — design doc only.)*

### Outstanding

- [ ] **Decisions Q1–Q5** (§10): mutability of `bytes`, `sha256` module
  placement, one-shot `sha256` return type, `bytes` as a table key, and
  `json.encode` trailing newline.
- [ ] **Phase 1 — `bytes` heap object, VM ops, GC pacing, and keyframes**
  (§2–§4, §6). `src/bytes.zig` (`ObjectType.bytes`), `opLen` / `opGetIndex` /
  `opSetIndex` / `valuesEqual` fast & slow paths, `type(b) == "bytes"`,
  byte-charged GC pacing (`gc.stringUnits`), `bytes` built-in module & shared
  metatable (`src/stdlib/bytes.zig`, `pkg_resolve.builtin_modules`),
  `bytes.pack` / `bytes.unpack` / `bytes.packsize` (§5), disabling JIT
  recording of `sencode`/`sdecode` while JIT work is on hold (§3), snapshot
  format 32 → 33 (`HeapByteBuffer`, `HeapSha256`, `schema/trace.json`,
  regenerated Zig/TS codecs, `viz/src/snapshot.ts`).
- [ ] **Phase 2 — Streaming & one-shot SHA-256** (§6). `std.crypto.sha2.Sha256`
  wrapper (`ObjectType.sha256`, 105-byte serializable state), pure (no effect).
- [ ] **Phase 3 — Lossy UTF-8 decoding and convergence of all binary seams**
  (§4). `string.encode` returning `bytes`, `string.decode(b [, "strict" |
  "replace"])` and `b:decode([mode])`, `io` `"b"`-mode reads/writes, `aio`
  binary read/write/append, `proc` captured/streaming/stdin (§4.3, synced with
  doc 95), plus updating `docs/lua-stdlib-inventory.csv`,
  `docs/differences-from-lua.md`, tests, benchmarks, and fuzz shapes.
- [ ] **Phase 4 — C and Rust embedding APIs** (§2.3). `MH_BYTES`,
  `mh_bytes_new`, `mh_value_bytes` in `include/mahina.h` / `src/capi.zig`, and
  `Value::Bytes(Bytes)` in `embed/rust/mahina/`.
- [ ] **Phase 5 — `json.encode(v [, opts])`** (§7). `indent` and `sort_keys`
  options in `src/stdlib/json.zig` / `src/stdlib/json_encode.zig`, disabling
  the depth-insensitive `sparse` cache when indented.
- [ ] **Phase 6 — Retire `tools/lib` workarounds** (§8). Delete
  `tools/lib/bytes.mah`, `tools/lib/json_fmt.mah`, and the non-pipeline parts
  of `tools/lib/digest.mah` (the whole file once doc 95's streaming reads
  land); replace manual `u32_le`/`u64_le` helpers in `tools/fuzz/`.
- [ ] **Defer until JIT work resumes:** native/tier-1a IR lowering for `bytes`
  indexing (`guard_bytes`, `blen`, `bload`, `bstore`), `sencode`, and `sdecode`
  (§3).

## 1. Why this exists

Rewriting mahina's Python tooling into mahina itself (`TODO.md`, *"What the
Python tools needed that mahina lacks"*) exposed four tightly related gaps in
the binary and JSON surface:

1. **Byte buffers are plain tables.** `io` `"b"`-mode reads, `proc` captures,
   and `aio.read(p, "b")` pack fresh byte arrays into `ArrayPart.Lane.u8`
   (`Table.initBytes`), which costs 1.125 B/byte on the happy path — **not** a
   full 16-byte `Value` per byte — but every other path falls off that cliff:
   `string.encode` and Lua loops build element-by-element via `t.set` (doubling
   capacity up to 2×), any out-of-range write silently widens permanently to
   `i16` (2.125 B/byte) or `.value` (**16 B/byte = 1.6 GB for 100 MB**),
   keyframes serialize every byte as a 9-byte `SnapValue` (**900 MB** on wire
   for 100 MB), the GC charges **0 bytes** for table backing storage, tables
   compare by identity instead of content (`==` is always `false`), and the C
   and Rust APIs have no zero-copy byte slice. Every tool had to import
   `tools/lib/bytes.mah` for `equal`, `slice`, `concat`, `to_hex`, `from_hex`,
   and hand-rolled `u32_le`/`u64_le` bit shifts in `tools/fuzz/runner.mah`.
2. **No SHA-256.** `tools/hashgate.mah`, `bench/run.mah`, and
   `tools/fuzz/runner.mah` had to spawn `sha256sum`/`shasum` subprocesses per
   digest (`tools/lib/digest.mah`), and re-run 100 MB stdout programs through a
   synchronous `proc.pipe` into `sha256sum`.
3. **No lossy UTF-8 decoding.** `string.decode` rightly defaults to strict
   UTF-8 (doc 06), so decoding arbitrary child `stderr` for display required
   an 88-line pure-mahina UTF-8 decoder in `tools/lib/bytes.mah`.
4. **No formatted / key-sorted `json.encode`.** `json.encode` only emits
   compact single-line JSON, forcing a 78-line pure-mahina pretty-printer in
   `tools/lib/json_fmt.mah`.

All four belong in the deterministic core standard library (pure, zero host
effects, available on CLI, embedding, and `wasm32-freestanding`).

## 2. Representation: new heap type (`bytes`) vs. packed `u8`-lane table

We weigh the right **end-state architecture** (Rule Z-7), not what is cheapest
to patch in first.

- **Option A — New GC heap type (`ObjectType.bytes`, `type(b) == "bytes"`):**
  a dedicated heap object owning one contiguous `[]u8` allocation (exact byte
  length, no presence bitmap, no slot-0 hole, shared built-in metatable).
- **Option B — Packed `u8`-lane `Table` (keep doc 06's "bytes are tables"
  model, add free helper functions and fix `string.encode`/keyframes/GC on
  tables).**

### 2.1 Axis-by-axis comparison

| Surface | Option A: `ObjectType.bytes` | Option B: `u8`-lane `Table` |
|---|---|---|
| **`type(b)`** | `"bytes"` — unambiguously distinct from `{1, 2, 3}`. `json.encode(b)` raises instead of silently emitting `[104, 105]`. `tostring(b)` renders `bytes: 0x…` (or `bytes[N]`). | `"table"` — indistinguishable from an ordinary integer array; `json.encode` emits an array of ints; `tostring` prints `table: 0x…`. |
| **Indexing** | 1-based `b[i]` returns int `0..255` (`nil` out of range). Under Q1=A (mutable fixed-length), `b[i] = v` writes `0..255` and raises on non-byte or out-of-range — never widens, never creates holes. Non-integer keys resolve methods via `bytes_metatable.__index = bytes`. | `t[i]` returns int `0..255` or `nil`. `t[i] = v` accepts any value: storing `-1`, `256`, `nil`, or `"x"` permanently widens the array to `i16` (2.125 B/byte) or `.value` (16 B/byte), or punches a hole that breaks `Table.byteRun()`. |
| **`#b`** | O(1) direct `b.len` field read in `opLen` (identical to `.string`). | O(1) fast path when gap-free; O(log n) `lengthSearch` once a hole exists. Always carries a slot-0 hole. |
| **Iteration** | `b:bytes()` yields `(i, byte)` for `1..#b`; `ipairs(b)` works directly via `iterableArg`/`iterableGetInt` in `src/stdlib/base.zig`. `pairs(b)` raises (matching strings; no hash keys). | `ipairs(t)`, `pairs(t)`, and `next(t, k)` all work out of the box. |
| **Equality (`==`)** | **Content equality**: `a.id == b.id` short-circuit, then `a.len == b.len and std.mem.eql(u8, a.bytes(), b.bytes())` in `valuesEqual` (`opEqNe` routes distinct-id `.bytes`/`.bytes` to `opEqNeSlow`, zero cost on ints/floats/strings/same-id). `rawequal(a, b)` stays identity (`id == id`). | **Identity equality** (`GcHeader.id`). Two byte arrays with identical contents are never `==`. Changing `==` on tables would break Lua table semantics; adding a hidden metatable creates a half-type in a table's skin. |
| **`table.*`** | Refused (`table expected, got bytes`). `bytes` provides byte-safe `slice`, `concat`, `clone`, `copy`, `fill`, `pack`/`unpack`. | All `table.*` functions run on byte arrays — including footguns (`table.insert(b, "x")` widens to 16 B/slot; `table.concat(b)` decimal-stringifies bytes into `"72105"`). |
| **GC accounting** | Exact byte-charged pacing via `Heap.string_debt` (renamed `byte_debt`, charging `len / nominal_object_bytes` = `len / 256` units on creation and refunding in `destroyObject`, reusing doc 80 §3 verbatim). A 100 MB (100,000,000 B) buffer charges 390,625 units immediately. Zero impact on `Table` or JIT `astore_append`. | **0 bytes charged today.** A loop reading 100 MB files looks like 1 object per file and allocates gigabytes before the 1,024-object threshold fires. Charging `ArrayPart` bytes on `Table` requires deterministic charge/refund hooks across every alloc, grow, shrink, widen, deflate, restore, and native JIT `astore_append` path. |
| **Keyframes** | Raw length-prefixed bytes (`HeapByteBuffer`, new `obj_type = 11`; tag 9 `HeapBytes` is already internal `ByteBuf`). Snapshot format **32 → 33**. **100 MB = 100.0 MB** on wire (1.00×). | `HeapTable` encodes every array slot as a 9-byte `SnapValue` (`tag: u8` + `payload: u64`): **100 MB = 900 MB** on wire (9×) plus a 900 MB `ArrayList(SnapValue)` during capture. Fixing this requires a special packed-u8 wire encoding in `HeapTable`, which still bumps snapshot format 32 → 33. |
| **C & Rust APIs** | Adds `MH_BYTES = 8` to `mh_type`, `mh_bytes_new(vm, mh_str, &out)` and `mh_value_bytes(vm, v, &out)` (zero-copy `const uint8_t *ptr, size_t len` slice, identical to `mh_value_str`), and `Value::Bytes(Bytes)` in Rust (`as_bytes(&self) -> &[u8]`, `vm.create_bytes(&[u8])`). O(1) at 100 MB. | Remains `MH_TABLE` / `Value::Table`. Embedders either make 100M `mh_table_get` FFI calls or rely on a fallible `mh_table_as_bytes` helper that fails whenever the table is not a gap-free `u8` run. |
| **wasm** | Pure Zig (`src/bytes.zig`, `std.crypto.sha2.Sha256`), zero `std.Io`/OS use (Rule Z-2). Works identically on `wasm32-freestanding`. | Already works on wasm32. |
| **Visualiser (`viz/`)** | Regenerate `viz/src/gen/generated.ts` from `schema/trace.json` and add `HeapByteBuffer` + `HeapSha256` cases in `viz/src/snapshot.ts` (`heapRefDisplay` showing e.g. `bytes[N]` with a short hex preview). | Renders as `table: 0x…`, and a large `HeapTable` materialises millions of JS `SnapValue` objects in the browser decoder. |
| **JIT (on hold)** | Recording aborts on `b[i]`/`b[i]=v`/`#b`/`b==b2`/`string.encode`/`string.decode` → tier-0 fallback (**10–15× slower** for ad-hoc per-byte Lua loops; see §3). Bulk native ops (`==`, `slice`, `hex`, `pack`/`unpack`, `sha256`, `decode`) are faster than JIT'd Lua. | Already JIT-compiled via `.u8` lane (`aload` `movzx`, `astore`, `alen`, `sencode`, `sdecode`). |

### 2.2 Memory and time at 100 MB

Baseline measurements on this machine (Linux x86-64, ReleaseFast, 100 MB =
100,000,000 bytes; `io_read_all_bin` from doc 65 §9, `proc.run` 102.4 MB
capture from `io_write 25000` measured 2026-12-28):

| Operation (100 MB) | Today (`u8`-lane `Table`) | Option A (`ObjectType.bytes`) |
|---|---|---|
| **Live heap footprint** | **112.5 MB** (`initBytes`: 100 MB data + 12.5 MB presence bitmap + slot 0); **225 MB peak** during `string.encode` (`t.set` doubling); **1,600 MB** if widened to `.value` | **100.0 MB** exact payload + 32 B header (1.00×; `LargeBlockCache` allocates blocks > 64 MiB at exact size, 64-B aligned) |
| **Keyframe wire size** | **900.0 MB** (100M × 9 B `SnapValue`) | **100.0 MB** (+ 4 B length prefix) |
| **GC pacing visibility** | **0 units** (invisible until object count hits `next_gc`) | **390,625 units** (`100_000_000 / 256`), collected promptly |
| **`io.open(..., "rb"):read("a")`** | **63 ms** (reads into `io_scratch`, then allocates 112.5 MB + `memcpy` 100 MB + `memset` 12.5 MB bitmap) | **~45–55 ms** (reads into `io_scratch`, allocates 100.0 MB + single `memcpy`; no 12.5 MB bitmap alloc or `memset`) |
| **`string.encode(s)`** | **~1–2 s** today (`src/stdlib/string.zig:2455` loops `t.set` per byte; ~50 ms if rewritten to `initBytes`) | **~20–30 ms** (single exact 100 MB alloc + `memcpy`) |
| **`string.decode(b)` (valid UTF-8)** | **~200–400 ms** today (`src/stdlib/string.zig:2478` loops `t.getInt` + `buf.append`; ~40 ms if using `byteRun`) | **~30–45 ms** (zero-copy `utf8ValidateSlice` directly on `b.bytes()` + `Heap.intern`) |
| **`a == b` (equal 100 MB)** | **~1.5 s** (tier-0 Lua loop in `tools/lib/bytes.mah`) / **~80 ms** (JIT) | **~15–25 ms** (`std.mem.eql` SIMD `memcmp`) |
| **`sha256(b)`** | **~614 ms** (`proc.run` capture) + `sha256sum` spawn/pipe | **~70–120 ms** in-process (`std.crypto.sha2.Sha256`, zero subprocess) |
| **Ad-hoc Lua byte loop** `for i=1,#b do s=s+b[i] end` | **~0.1–0.2 s** (JIT native `.u8` `aload`, ~1–2 ns/byte) | **~1.5–2.5 s** while JIT is on hold (tier-0 `opGetIndex` fast path, ~15–25 ns/byte) |

### 2.3 Verdict: Option A (`ObjectType.bytes`)

Option A is the right end state (Rule Z-7). A `u8`-lane table can never provide
content `==`, cannot distinguish binary data from `{1, 2, 3}`, cannot prevent
silent 16× widening or holes, cannot give C/Rust embedders a guaranteed
zero-copy slice, permanently pays a 12.5% bitmap tax, and pushes GC byte debt
into the hottest table and JIT paths.

`ObjectType.bytes` is a small, self-contained GC object (mirroring `String` and
`File`):

```zig
pub const Bytes = struct {
    header: GcHeader,
    len: usize,
    data: ?[*]u8, // exact `len`-byte allocation; null iff len == 0
};
```

- `ObjectType` (`src/object.zig`) appends `bytes` (ordinal 10) and `sha256`
  (ordinal 11). (Note `ObjectType.bytebuf` at ordinal 9 remains the internal
  native-activation scratch buffer; it is never program-visible. On the
  keyframe wire, `HeapObject.obj_type` 10 is already `HeapHostNative`, so
  `HeapByteBuffer` takes wire tag 11 and `HeapSha256` takes wire tag 12.)
- `Value.TypeName` (`src/value.zig`) adds `.bytes` (`type(b) == "bytes"`). A
  `sha256` hasher reports `type(h) == "userdata"` (matching `file`), with
  `__name = "SHA256"`.
- `Vm` holds two rooted shared metatables: `bytes_metatable` (`__index =
  bytes`, `__metatable = "bytes"`) and `sha256_metatable` (`__index =
  sha256_methods`, `__metatable = "SHA256"`), returned by `Vm.metatableOf`
  alongside `string_metatable` and `file_metatable`.
- C ABI (`include/mahina.h`, `src/capi.zig`): adds `MH_BYTES = 8` to `mh_type`
  and two functions mirroring `mh_string_new` / `mh_value_str`:
  - `mh_status mh_bytes_new(mh_vm *vm, mh_str data, mh_value *out);`
  - `mh_status mh_value_bytes(mh_vm *vm, mh_value v, mh_str *out);`
  (borrowed slice, valid under the existing `VALUE LIFETIME` rules until the
  next VM call or GC).
- Rust crate (`embed/rust/mahina/`): adds `Value::Bytes(Bytes)` with
  `Bytes::as_slice(&self) -> &[u8]` (or `to_vec`) and `Vm::create_bytes(&self,
  data: &[u8]) -> Result<Bytes>`.

**Doc 92 built-in module name reservation:** adding `"bytes"` to
`pkg_resolve.builtin_modules` (`src/pkg_resolve.zig`) claims the bare module
name `bytes` globally: no project may `require("bytes")` for a local
`bytes.mah`, and `mahina add`/`install` will refuse a dependency named `bytes`.
If Q2 chooses `crypto` for SHA-256, `"crypto"` is likewise claimed globally.

## 3. How the JIT meets `bytes` (JIT work is on hold)

JIT feature work is on hold, so traces must stay **100% correct and
8-mode-identical** without adding new IR ops or nativegen lowerings.

### 3.1 Correctness audit of the existing recorder

Every existing recorder entry point has been checked against `ObjectType.bytes`:

- **`get_index` / `set_index`** (`src/trace_recorder.zig:3865`, `2403`): guard
  `vtab.heapType() == .table`; `.bytes` aborts cleanly with `.bad_type`.
- **`len`** (`src/trace_recorder.zig:2366`): handles only `.table` and
  `.string`; `.bytes` aborts cleanly with `.nyi_opcode`.
- **`eq` / `ne`** (`src/trace_recorder.zig:5454`): `eqRef` checks numbers,
  booleans, strings, tables, and cross-type folds gated on `b_pinned and
  c_pinned`. A `.bytes` operand is not pinned, so every `==`/`~=` touching a
  `bytes` value aborts cleanly.
- **`type(v)`** (`src/trace_recorder.zig:7700`): `pinHeapTypeOf` switches on
  `.table/.string/.native/.function` with `else => return self.abort(.bad_type)`.
- **`.value`-lane table loads** (`src/trace_recorder.zig:3856`): any heap type
  other than table/string/closure/native aborts with `.nyi_opcode`.
- **REQUIRED CHANGE — `string.encode` and `string.decode`**: today,
  `src/stdlib/string.zig:2510-2511` marks both `.recorded = .encode` / `.decode`,
  and `src/trace_ir.zig:1444` declares `IrOp.sencode` as `.{ .result = .table,
  .fresh_table = true }` while `recBSDecode` emits `guard_table` and calls
  `stralloc.sdecodeRuntime` (which casts to `*Table`). Leaving them recorded
  after `string.encode` returns `.bytes` would cause immediate type confusion.
  **Fix:** drop `.recorded` from `string.encode` and `string.decode` (or abort
  immediately with `.nyi_opcode` in `recBSEncode`/`recBSDecode`) while JIT work
  is on hold. All `bytes.*` and `sha256` natives have `.recorded = null` and
  act as ordinary trace barriers.

### 3.2 Plain statement of the loop cost while JIT is on hold

This is the one real short-term regression of Option A over Option B, stated
plainly:

- A tight Lua loop indexing a `bytes` buffer (`for i = 1, #b do acc = acc +
  b[i] end`) will **abort trace recording** and execute on **tier-0** (`opGetIndex`
  with an inline `.bytes` fast path), costing **~15–25 ns/byte (~1.5–2.5 s for
  100 MB)**.
- On Option B (`.u8`-lane `Table`), the same loop compiles natively today
  (`guard_table` + `guard_lane(.u8)` + `aref` + `guard_bounds` + `guard_present`
  + `aload` `movzx`) at **~1–2 ns/byte (~0.1–0.2 s for 100 MB)** — **10–15×
  faster** for ad-hoc per-byte Lua loops.

Why this does **not** reverse the Option A decision:

1. Every hot byte loop in mahina's own tools (`equal`, `slice`, `concat`,
   `to_hex`/`from_hex`, lossy UTF-8 decode, `sha256`, `u32_le`/`u64_le`
   unpacking) moves out of Lua into native Zig/SIMD where it runs at **0.2–1
   ns/byte** — faster than even a JIT'd Lua loop.
2. The remaining ad-hoc Lua byte loops in the repo (`tools/check-jit-boundaries.mah`
   scanning Zig sources, `tools/fuzz/rng.mah` hashing short seed strings) run
   over kilobytes, where 20 ns/byte is sub-millisecond.
3. When JIT work resumes, lowering `bytes` indexing is strictly simpler and
   faster than `.u8`-lane `Table` (no `guard_lane`, no `guard_present` bitmap,
   no metatable check, no grid check — just `guard_bytes` + bounds compare +
   `movzx`).

## 4. Callers, consumers, and what changes

Every binary I/O and text↔bytes seam converges on `bytes`. Per Rule #8, there
is **no backwards-compatibility fallback** accepting plain tables where `bytes`
is expected; callers that have a Lua table of integers convert explicitly with
`bytes.from_table(t)`.

### 4.1 `io` and `aio`

- **`io` (`src/stdlib/io.zig`)**:
  - `f:read("a")` and `f:read(n)` on a `"b"`-mode file return **`bytes`**
    (`read(0)` returns empty `bytes` if not at EOF, `nil` at EOF).
  - `f:write(...)` on a `"b"`-mode file accepts **`bytes`**, `string` (UTF-8
    bytes), and `number` (coerced to ASCII text). Plain tables are rejected.
  - Text-mode files and `io.stdout`/`io.stderr` continue to **refuse `bytes`**
    (doc 65 D3: text streams take text).
  - Effect-log wire (`EffectBytes`, tag 5) already stores raw `[]const u8` —
    **no effect-log format change**.
- **`aio` (`src/stdlib/aio.zig`)**:
  - `await aio.read(path, "b")` returns **`bytes`**.
  - `await aio.write(path, data)` and `await aio.append(path, data)` accept
    `string` or **`bytes`**. Plain tables are rejected.
  - Uses `EffectBytes` — **no effect-log format change**.

### 4.2 `string.encode` and `string.decode` (including lossy UTF-8)

- `string.encode(s)` / `s:encode()`: returns **`bytes`** (single exact-size
  `memcpy` of `s.bytes()`). Total, never fails.
- `string.decode(b [, mode])` and `b:decode([mode])` (same core):
  - Accepts **`bytes`** only (plain tables are rejected).
  - `mode` omitted, `nil`, or `"strict"`: validates UTF-8 via
    `std.unicode.utf8ValidateSlice(b.bytes())`, raises a catchable error on any
    ill-formed byte sequence, and interns `b.bytes()` directly on success (zero
    copy).
  - `mode == "replace"`: fast-paths valid UTF-8 with zero extra allocation; on
    invalid UTF-8, decodes into a scratch buffer replacing each **maximal
    subpart of an ill-formed subsequence** with `U+FFFD` (Unicode Standard §3.9
    / WHATWG Encoding — identical to Rust `String::from_utf8_lossy`, Python
    `.decode("utf-8", "replace")`, and `tools/lib/bytes.mah:101-189`).
  - Any other `mode` raises a bad-argument error.

### 4.3 `proc` — shared contract with `docs/design/95-process-jobs.md`

The following contract was agreed with `@bold-whale` and is stated identically
in `docs/design/95-process-jobs.md`:

1. **Captured streams (`r.stdout`, `r.stderr`, `r.stages[i].stderr`)** from
   `proc.run`, `proc.pipe`, and finished background jobs (`await job` /
   `job:wait()` / `job:poll()`): return **`bytes`** (`type(x) == "bytes"`), or
   `nil` when the stream was not captured (`"null"`, `"inherit"`, `"merge"` on
   `stderr`, `"stream"`, or `{ file = path }`).
2. **Streaming reads** (`stdout = "stream"` / `stderr = "stream"`, read via
   `await job:read_stdout([n])` / `await job:read_stderr([n])`): each awaited
   read returns a non-empty **`bytes`** chunk (up to `n` bytes when positive
   integer `n` is given, default read quantum 64 KiB) or **`nil`** at EOF
   (`n < 1` raises an argument error so a chunk is never empty and `nil`
   unambiguously means EOF).
3. **Input (`stdin`)**: accepts **`string`** (its UTF-8 bytes), **`bytes`**,
   `{ file = path }`, or `{ inherit = true }` (omitted/`nil` = empty closed
   stdin). Plain byte-array tables are no longer accepted (Rule #8). Interactive
   `stdin = "stream"` / `job:write_stdin` is deferred from doc 95 v1, and when
   added will accept `string` or `bytes` identically.
4. **Effect-log & keyframe note**: returning `bytes` does not change
   `proc_run`'s wire format (`proc_run` already carries raw length-prefixed
   bytes). Effect format remains **14** for doc 94.

### 4.4 Explicit list of existing files that change

- **Core tests expecting tables from binary seams:**
  - `src/interp_io_test.zig` (`"rb"` reads checking `type == "table"`, `"wb"`
    writes passing `{ ... }`)
  - `src/interp_aio_test.zig` (`aio.read(..., "b")` and `aio.write(..., {…})`)
  - `src/interp_proc_test.zig` (`proc.run` tests passing `{ ... }` to `stdin`
    or asserting `type(r.stdout) == "table"`)
  - `src/interp_semantics_test.zig` (`string.encode`/`string.decode` table tests)
  - `src/stdlib/string.zig` unit tests for `sEncode`/`sDecode`
- **JIT tests / fuzz shapes assuming `string.encode` returns a table:**
  - `src/interp_trace_test.zig` (lines ~11005, 13378, 13739)
  - `src/nativegen_lowering_test.zig`, `src/tropt.zig` (`sencode`/`sdecode`
    tests — either keep testing IR directly or retire until JIT lowers `bytes`)
  - `tools/fuzz/shapes/{strings,mutate,mutate_runtime,mutate_tables,aliases}.mah`
    (shapes calling `table.freeze(string.encode(...))` or storing out-of-range
    ints into `string.encode(...)`)
- **Benchmarks & CLI tools:**
  - `bench/stdlib/io_read_all_bin.lua` (comment only; `#b` works unchanged)
  - `tools/check-jit-boundaries.mah` (replace table byte accumulator with
    `b:slice` / `bytes.concat`)
  - `tools/fuzz/runner.mah`, `tools/test_fuzz_jit.mah` (drop `u32_le`/`u64_le`/
    `make_u32_le`/`make_u64_le`/`copy_zeroing`, use `bytes.unpack`/`bytes.pack`/
    `==`/`sha256`)
  - `tools/hashgate.mah`, `tools/test_hashgate.mah`, `tools/bench_profile.mah`,
    `tools/jit_board.mah`, `tools/glue-census.mah`, `tools/junit-merge.mah`,
    `tools/test_bench_tools.mah`, `tools/test_jit_boundaries.mah`,
    `bench/run.mah`, `bench/embed/{run,tracecall}.mah`, `tools/lib/fs.mah`,
    `tools/lib/init.mah` (migrate off `tools/lib/{bytes,digest,json_fmt}.mah`)
- **Docs:** `docs/lua-stdlib-inventory.csv`, `docs/differences-from-lua.md`,
  `docs/design/06-strings-and-bytes.md` (follow-up note pointing to doc 94).
- **Unchanged callers:** `tests/pty_foreground_test.zig` (`string.decode(r.stdout)`)
  and `tools/fuzz/rng.mah` (`local b = string.encode(s); b[i]`) continue to work
  unchanged.

## 5. `bytes` API and `pack`/`unpack` (one unified binary codec)

`string.pack`, `string.unpack`, and `string.packsize` are `"not-started"` in
`docs/lua-stdlib-inventory.csv` and do not fit mahina's UTF-8 `string` type.
They **move onto `bytes`** as the **single** integer/float binary codec — there
is **no** second set of `read_u32_le` / `write_u32_le` methods beside them.

In `docs/lua-stdlib-inventory.csv`, `string.pack`, `string.packsize`, and
`string.unpack` move to `excluded` (pointing to `bytes.pack` / `bytes.packsize`
/ `bytes.unpack`), mirroring `utf8.*` in doc 06.

### 5.1 Constructors, operations, and methods

All functions live in the `bytes` module (which is also `bytes_metatable.__index`,
so `bytes.foo(b, ...)` and `b:foo(...)` are the same function):

| Function / method | Behaviour |
|---|---|
| `bytes.new(n [, fill])` | New `n`-byte buffer (`n >= 0`), filled with `fill` (`0..255`, default `0`). |
| `bytes.from_table(t)` | New `bytes` from dense `t[1..#t]` of integers `0..255` (raises on non-byte). |
| `bytes.from_hex(s)` | Parse hex string (upper/lower, ASCII whitespace ignored; raises on odd digits or non-hex). |
| `bytes.concat(...)` | Concatenate any number of `bytes` values into one new `bytes` in a single allocation (`..` stays text-only; strings convert explicitly via `s:encode()`). |
| `b:slice([i [, j]])` | Copy subrange `i..j` (1-based inclusive, negative indices from end, clamped like `string.sub`) into a new `bytes`. |
| `b:clone()` | Copy `b` into a fresh `bytes` (equivalent to `b:slice(1, #b)`). |
| `b:hex()` | Lowercase hex `string` (`2 * #b` ASCII chars). |
| `b:decode([mode])` | Same as `string.decode(b [, mode])` (`"strict"` or `"replace"`). |
| `b:bytes()` | Stateless iterator yielding `(i, byte)` for `i = 1..#b`. |
| `b:to_table()` | Materialise a plain Lua array `{ b[1], ..., b[#b] }` (useful for interop). |
| `b:fill(byte [, i [, j]])` | *(Under Q1=A mutable)* Fill range `i..j` in place with `byte` (`0..255`); returns `b`. |
| `b:copy(dst_pos, src [, src_i [, src_j]])` | *(Under Q1=A mutable)* Copy bytes from `src` (`bytes`, overlap-safe `memmove` when `src == b`) into `b` starting at 1-based `dst_pos`; raises if out of bounds; returns `b`. |
| `bytes.pack(fmt, ...)` | Pack values according to `fmt` into a new `bytes`. |
| `b:pack(pos, fmt, ...)` | *(Under Q1=A mutable)* Pack values according to `fmt` directly into `b` starting at 1-based `pos`, returning `next_pos`; raises if it would exceed `#b` (zero allocation, checks length before writing so failure writes nothing). |
| `bytes.unpack(fmt, b [, pos])` / `b:unpack(fmt [, pos])` | Unpack values from `b` starting at 1-based `pos` (default `1`, negative from end), returning `v1, ..., vk, next_pos`. |
| `bytes.packsize(fmt)` | Return exact byte size of a fixed-size format string (raises on variable-length `s`/`z`). |

Note on `b:unpack` vs `bytes.unpack`: the free form `bytes.unpack(fmt, b [, pos])`
mirrors Lua 5.4's argument order (`string.unpack(fmt, s [, pos])`), while the
method form `b:unpack(fmt [, pos])` puts `self` first — `bytes.unpack` detects
whether arg 1 is `bytes` (`b:unpack(fmt [, pos])`) or `string`
(`bytes.unpack(fmt, b [, pos])`) cleanly because `bytes` and `string` are
disjoint types. Same for `bytes.pack(fmt, ...)` vs `b:pack(pos, fmt, ...)`.

### 5.2 Deterministic format string rules

Follows Lua 5.4 §6.4.2 with **platform-dependent options removed** so x86-64,
arm64, and wasm32 always produce byte-identical output (doc 02):

- **Byte order:** `<` little-endian (**default**), `>` big-endian. `=`
  (native endianness) is **rejected** with an error naming `<` and `>`.
- **Fixed-width integers:**
  - `b` / `B`: signed / unsigned 1-byte (`i8` / `u8`)
  - `h` / `H`: signed / unsigned 2-byte (`i16` / `u16`)
  - `i[n]` / `I[n]`: signed / unsigned `n`-byte integer (`n` in `1..8`, default
    `4` when omitted; 8-byte `I8` wraps into mahina's `i64` bit pattern,
    matching Lua 5.4's `lua_Integer`)
  - `l` / `L` / `j` / `J`: signed / unsigned 8-byte (`i64` / `u64`, fixed —
    never host `long`)
  - `T` (`size_t`) is **rejected** (differs between wasm32 and 64-bit native).
- **Floats:** `f` (IEEE-754 binary32), `d` and `n` (IEEE-754 binary64).
- **Byte runs:**
  - `cN`: fixed `N`-byte `bytes` (zero-padded on pack if shorter, raises if
    longer; unpacks as a `bytes` of length `N`; pack accepts `bytes` or
    `string`)
  - `s[n]`: length-prefixed `bytes` with `n`-byte unsigned length (`n` in
    `1..8`, default `4`, fixed — never `size_t`)
  - `z`: NUL-terminated `bytes` (pack rejects embedded NUL; unpack returns
    `bytes` up to NUL)
- **Padding & alignment:** `x` (one zero byte), `Xop` (align to `op`), `![n]`
  (max alignment `n`, power of 2 in `1..16`; bare `!` without `n` is rejected
  as host-dependent; default max alignment is `1`, i.e. packed).

Example in `tools/fuzz/runner.mah`:
```lua
local ver = raw:unpack("<I4", 1)
local has_root, owners_len, pos = raw:unpack("<BI4", start_pos)
local copy = raw:clone()
copy:pack(seq_start, "<I8", 0)
```

## 6. SHA-256 (one-shot and incremental streaming)

SHA-256 is a **pure, deterministic function** backed by Zig 0.17.0's
`std.crypto.sha2.Sha256` (`lib/std/crypto/sha2.zig`):

- **No host effect:** never touches `HostSystem` or the effect log; works in
  embedded VMs with `system = 0` and on `wasm32-freestanding`.
- **Placement:** shown below under `bytes` (avoiding a second doc 92 module
  name); Q2 asks whether it should live in a dedicated `crypto` module instead.
- **One-shot:** `bytes.sha256(data)` accepts `bytes` or `string` (UTF-8 bytes)
  and returns the 32-byte `bytes` digest (see Q3 for 32-byte `bytes` vs
  64-char hex `string`). With `bytes` returned, `bytes.sha256(x):hex()` gives
  the 64-char lowercase hex digest.
- **Incremental streaming** (for inputs too large to hold in memory — e.g. a
  multi-GB file or a streaming `proc` pipe):
  ```lua
  local h = bytes.sha256_new()
  while true do
      local chunk = f:read(65536) -- or await job:read_stdout(65536)
      if not chunk then break end
      h:update(chunk)             -- accepts bytes or string; returns h
  end
  local raw = h:digest()          -- 32-byte bytes; non-destructive!
  local hex = h:hex()             -- 64-char lowercase hex; non-destructive!
  local h2  = h:clone()           -- O(1) copy of the 105-byte state
  ```
- **Non-destructive finalization:** `:digest()` and `:hex()` copy the 105-byte
  `Sha256` state struct before calling `.final(&out)`, so calling `:hex()` does
  not corrupt or close `h` (matches Python `hashlib.sha256`).
- **Keyframe serialization (`HeapSha256`, `obj_type = 12`):**
  `std.crypto.sha2.Sha256`'s entire state is four plain fields (`s: [8]u32`,
  `buf: [64]u8`, `buf_len: u8`, `total_len: u64` — 105 bytes total, zero heap
  allocations). Serializing those 105 bytes in `schema/trace.json` guarantees
  that a keyframe captured mid-stream restores and resumes byte-identically.

## 7. `json.encode(value [, opts])`

Extends `src/stdlib/json.zig` and `src/stdlib/json_encode.zig` in place.

### 7.1 Options

`opts` is optional (`nil` or omitted = today's compact single-line output,
byte-for-byte unchanged). When present, `opts` must be a table; unknown option
keys raise an error.

- `indent`: `nil | false | integer (0..64) | string (<= 64 UTF-8 bytes)`
  - `nil` or `false`: compact (`","`, `":"`, no newlines).
  - Non-negative integer `n`: `n` ASCII spaces per nesting level (`0` emits
    newlines with 0 leading spaces, matching Python `indent=0`).
  - String `s`: used verbatim per nesting level (e.g. `"\t"` or `"  "`).
  - When active: non-empty arrays and objects emit `"\n"` after `[`/`{`,
    `indent * (depth + 1)` before each element/entry, `": "` between object key
    and value, `",\n"` between items, and `"\n"` + `indent * depth` before
    `]`/`}`. Empty containers stay single-line (`"[]"` and `"{}"`).
  - No trailing newline (see Q5).
- `sort_keys`: `boolean` (default `false`; non-boolean non-nil raises).
  - `false`: object keys follow mahina's deterministic table insertion order
    (`t.hash.nextLive`, exact same order as `next`/`pairs`).
  - `true`: object keys are gathered into a temporary slice and sorted by UTF-8
    byte order (`std.mem.order(u8, a.bytes(), b.bytes())`, identical to Unicode
    code-point order and Lua `<` on strings).

### 7.2 Arrays vs. objects, numbers, `bytes`, and DAG cache

- **Arrays vs. objects:** unchanged from `src/stdlib/json_encode.zig:150-188`
  (`json.null` / `nil` → `null`; `json.empty_array` or empty table with
  `metatable == json.empty_array` → `[]`; empty `{}` → `{}`; dense positive
  integers `1..n` → `[...]`; string-keyed table → `{...}`; holes, key `0`,
  mixed keys, cycles, depth > 64, or output > 16 MiB raise).
- **Numbers:** unchanged (`int` → exact decimal; finite `float` → shortest
  `io.formatFloat` with `.0` suffix when integral-looking, `-0.0`/`0.0`;
  NaN/Inf raise).
- **`bytes` and `sha256`:** rejected with `"json.encode: unsupported value
  type"` (callers convert explicitly via `b:hex()` or `b:decode()`).
- **Sparse-table memoization bug to avoid (`enc.sparse`):**
  `src/stdlib/json_encode.zig:203` caches rendered bytes of mostly-deleted
  tables so DAG revisits skip rescanning dead slots. When `indent` is active,
  a non-empty container's rendered bytes depend on `depth` (its indentation
  prefix). When `indent` is active, skip `enc.sparse` for non-empty containers
  (or key it on `(table, depth)`).

### 7.3 Exact comparison with `tools/lib/json_fmt.mah`

For every value `tools/lib/json_fmt.mah` accepts,
`json.encode(v, { indent = 2, sort_keys = ... }) .. "\n"` is **byte-for-byte
identical** to `json_fmt.encode(v, { indent = 2, sort_keys = ... })` (same
empty `[]`/`{}`, same `": "`, same `",\n"`, same key sort order, same scalar
formatting). Unlike `json_fmt.mah`, built-in `json.encode` also catches cycles,
enforces the 64-level depth and 16 MiB size limits, handles `json.empty_array`
metatables, and avoids O(n) intermediate Lua string allocations.

## 8. Which `tools/lib` code disappears

| File / symbol | Disposition | Replaced by |
|---|---|---|
| `tools/lib/json_fmt.mah` (78 lines) | **Deleted** | `json.encode(v, { indent = 2, sort_keys = ... })` |
| `tools/lib/bytes.mah` (191 lines) | **Deleted** | `==`, `b:slice`, `bytes.concat`, `b:hex`, `bytes.from_hex`, `string.decode(b, "replace")` / `b:decode("replace")` |
| `tools/lib/digest.mah` (191 lines) | **Deleted** *(see note)* | `bytes.sha256(data)` + `bytes.sha256_new()` with chunked `io.open(p, "rb")` reads (and chunked `job:read_stdout()` once doc 95 lands) |
| `tools/lib/init.mah` (`bytes`, `digest`, `json_fmt` exports) | **Trimmed** | Built-ins |
| `tools/fuzz/runner.mah` (`u32_le`, `u64_le`, `all_zero_range`, `copy_zeroing`) | **Deleted** | `raw:unpack("<I4", pos)`, `raw:unpack("<I8", pos)`, `raw:clone()` + `copy:pack(seq_start, "<I8", 0)` |
| `tools/test_fuzz_jit.mah` (`make_u32_le`, `make_u64_le`) | **Deleted** | `bytes.pack("<I4", ...)`, `bytes.pack("<I8", ...)` |

*Note on `tools/lib/digest.mah`:* `EMPTY_SHA256`, `pick_hash_cmd`,
`parse_hex_digest`, `sha256_bytes`, `sha256_string`, and `sha256_file` all
disappear immediately with doc 94. `pipe_sha256` (used by `tools/hashgate.mah`
to hash `io_write`'s 100 MB stdout without holding it all in memory) disappears
as soon as doc 95's streaming `job:read_stdout()` lands — or even before doc 95,
100 MB fits in a single 100 MB `bytes` buffer and hashes in ~100 ms, though
streaming via doc 95 keeps peak memory at ~64 KiB.

## 9. Phasing

Starting from the packages branch state (`effect_format_version = 14`,
`snapshot_format_version = 32`):

1. **Phase 1 — `bytes` core + `pack`/`unpack` + keyframes (v32 → v33) + JIT
   barrier:** `src/bytes.zig`, `src/stdlib/bytes.zig`, VM opcodes, GC
   byte-debt, disable `sencode`/`sdecode` recording, `schema/trace.json` +
   regenerated codecs + `viz/src/snapshot.ts`, `pkg_resolve.builtin_modules`.
2. **Phase 2 — SHA-256:** `std.crypto.sha2.Sha256` one-shot + incremental
   heap object (`HeapSha256` in the same v33 snapshot bump).
3. **Phase 3 — Lossy UTF-8 + seam convergence:** `string.encode`/`decode`,
   `io`, `aio`, `proc`, inventory CSV, `docs/differences-from-lua.md`, tests
   and fuzz shapes.
4. **Phase 4 — C and Rust APIs:** `MH_BYTES`, `mh_bytes_new`, `mh_value_bytes`,
   Rust `Value::Bytes` + `embed-test`.
5. **Phase 5 — `json.encode(v [, opts])`:** `indent`, `sort_keys`, `sparse`
   cache guard, unit & parity tests.
6. **Phase 6 — Tools cleanup:** delete `tools/lib/{bytes,json_fmt,digest}.mah`
   and manual unpackers, re-run all tool tests and `just hashgate`.

## 10. Questions

Only items that are genuinely a matter of taste:

- [ ] **Q1 — Mutability of `bytes`.**
  - **Option A (mutable fixed-length buffer):** `b[i] = v`, `b:pack(pos, fmt, ...)`,
    `b:fill`, and `b:copy` mutate in place with zero allocation (e.g. zeroing 8
    bytes inside a keyframe copy without copying the whole buffer again).
  - **Option B (immutable bytes value):** `b[i]` is read-only; all changes
    produce a new `bytes` via `bytes.pack`, `bytes.concat`, or `b:slice`.
    Eliminates aliasing mutations at the cost of copying when patching a large
    buffer.

- [ ] **Q2 — Where `sha256` lives.**
  - **Option A (under `bytes`):** `bytes.sha256(data)` and `bytes.sha256_new()`.
    Claims only one new built-in module name (`"bytes"`) under doc 92, and
    allows `b:sha256()` method chaining.
  - **Option B (new `crypto` module):** `crypto.sha256(data)` and
    `crypto.sha256_new()`. Claims a second built-in module name (`"crypto"`)
    under doc 92, and gives future cryptographic primitives (`hmac`, `blake3`,
    `sha512`) their own namespace.

- [ ] **Q3 — Return value of one-shot `sha256(data)`.**
  - **Option A (32-byte `bytes`):** callers wanting hex write
    `sha256(data):hex()`; callers wanting raw 32-byte digests get them directly
    without hex-decoding.
  - **Option B (64-char lowercase hex `string`):** matches `sha256sum` and
    `tools/lib/digest.mah` directly; callers wanting raw 32 bytes use the
    incremental hasher's `:digest()` or `bytes.from_hex(...)`.

- [ ] **Q4 — Using `bytes` as a table key (`t[b] = v`).**
  - **Option A (identity-keyed by `GcHeader.id`):** matches Lua tables and
    userdata with `__eq` (no change to `Table.set`/`HashPart`), with the
    caveat that `a == b` can be true while `t[a]` and `t[b]` are distinct
    entries.
  - **Option B (rejected as a table key):** `t[b] = v` raises (like `nil` and
    `NaN`), avoiding the `a == b` vs `t[a] ~= t[b]` mismatch; callers key on
    `b:hex()` or `b:decode()`.

- [ ] **Q5 — `json.encode` trailing newline when `indent` is set.**
  - **Option A (no trailing `"\n"`):** consistent with compact `json.encode`,
    Python `json.dumps`, and JS `JSON.stringify`; callers writing files append
    `"\n"`.
  - **Option B (append `"\n"` when `indent` is set):** matches
    `tools/lib/json_fmt.mah` directly so file writers don't append `"\n"`.
