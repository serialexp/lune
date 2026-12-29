# 94 — Compact `bytes`, SHA-256, lossy UTF-8, and `json.encode` — Design

Status: complete — Phases 1–6 and native JIT lowering implemented
Owner: Bart
Last updated: 2026-12-29

## Implementation status

Tracking the gap between this design and what's on `master`. Decisions Q1–Q5
were settled on 2026-12-28; Phases 1–6 implement them in a shadow checkout
(`~/Projects/lune-shadow-bytes`), one commit per phase with tests, gated on
`just test`, `just embed-test`, `just hashgate`, `zig build wasm`, `viz` tests
and build, and `just fuzz 0-49 --variants`.

*Numbering (synced after doc 93):* `ObjectType.rng = 11` (`HeapRng = 11`),
`ObjectType.bytes = 12` (`HeapByteBuffer = 12`), `ObjectType.sha256 = 13`
(`HeapSha256 = 13`); `SnapshotFile` v34 (doc 93 is v33), `EffectFile` v15.

### Done

- [x] **Representation decision — Option A (`ObjectType.bytes`).** A real
  `bytes` heap type rather than keeping `u8`-lane tables (Rule Z-7).
  2026-12-28.
- [x] **Decisions Q1–Q5** (§10): Q1=A (mutable, fixed length), Q2=A (SHA-256
  under `bytes`), Q3=A (one-shot `bytes.sha256` returns 32-byte `bytes`),
  Q4=B (`bytes` refused as a table key on write; reads return `nil`), Q5=A
  (no trailing newline in `json.encode`). 2026-12-28.
- [x] **Phase 1 — `bytes` heap object, VM ops, GC pacing, `pack`/`unpack`, and
  keyframes** (§2–§5). `src/bytes_obj.zig` (`ObjectType.bytes`), `opLen` /
  `opGetIndex` / `opSetIndex` / `valuesEqual` fast & slow paths, `type(b) ==
  "bytes"`, table-key refusal on write (Q4=B), byte-charged GC pacing
  (`gc.stringUnits`), `bytes` built-in module & shared metatable
  (`src/stdlib/bytes.zig`, `pkg_resolve.builtin_modules`), `bytes.pack` /
  `bytes.pack_into` / `bytes.unpack` / `bytes.packsize` (§5), turning off JIT
  recording of `sencode`/`sdecode` (the only JIT change, §3.1), snapshot format
  v34 (`HeapByteBuffer`, `HeapSha256`, `schema/trace.json`, regenerated Zig/TS
  codecs, `viz/src/snapshot.ts`), and 100 MB measurements (§2.2). 2026-12-28.
- [x] **Phase 2 — Streaming & one-shot SHA-256** (§6). `std.crypto.hash.sha2.Sha256`
  wrapper (`ObjectType.sha256`, 105-byte serializable state), pure (no effect),
  plus 100 MB timing on both native-host and baseline `-Dtarget=x86_64-linux`
  (`tools/mahina-cli.sh`) ReleaseFast builds (§2.2, §6). 2026-12-28.
- [x] **Phase 3 — Lossy UTF-8 decoding, seam convergence, and LSP** (§4).
  `string.encode` returning `bytes`, `string.decode(b [, "strict" | "replace"])`
  and `b:decode([mode])`, `io` `"b"`-mode reads/writes, `aio` binary
  read/write/append (with post-call mutation tests), `proc` captured/stdin
  (§4.3, synced with doc 95, with post-call mutation tests),
  `docs/lua-stdlib-inventory.csv` (and `src/lsp/` hover/completion/signatures),
  `docs/differences-from-lua.md`, tests, benchmarks, fuzz shapes, and
  before/after measurements of real-script byte loops (§3.2). 2026-12-28.
- [x] **Phase 4 — C and Rust embedding APIs** (§2.3). `MH_BYTES`,
  `mh_bytes_new`, `mh_value_bytes` in `include/mahina.h` / `src/capi.zig`
  (plus `hostrec`/`hostops`/`hostreplay`), and `Value::Bytes(Bytes)` in
  `embed/rust/mahina/`. 2026-12-28.
- [x] **Phase 5 — `json.encode(v [, opts])`** (§7). `indent` and `sort_keys`
  options in `src/stdlib/json.zig` / `src/stdlib/json_encode.zig`, skipping the
  depth-insensitive `sparse` cache when indented. 2026-12-28.
- [x] **Phase 6 — Retire `tools/lib` workarounds** (§8). Deleted
  `tools/lib/bytes.mah`, `tools/lib/json_fmt.mah`, and the non-pipeline parts
  of `tools/lib/digest.mah` (`pipe_sha256` remains until doc 95 streaming reads
  land); replaced manual `u32_le`/`u64_le` helpers in `tools/fuzz/`. Recorded
  the release-blocking JIT follow-up in `TODO.md`. 2026-12-28.

- [x] **Native JIT lowering for `bytes` indexing, `string.encode`, and
  `string.decode`** (§3). Subtype guards, fixed length, checked loads and
  precise stores, fresh bytes allocation and both UTF-8 modes in the IR
  interpreter and native backend. Includes fuzz and benchmark coverage.
  2026-12-29.

### Outstanding

_(none)_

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

| Surface | Option A: `ObjectType.bytes` (chosen) | Option B: `u8`-lane `Table` |
|---|---|---|
| **`type(b)`** | `"bytes"` — unambiguously distinct from `{1, 2, 3}`. `json.encode(b)` raises instead of silently emitting `[104, 105]`. `tostring(b)` renders `bytes: 0x…`. | `"table"` — indistinguishable from an ordinary integer array; `json.encode` emits an array of ints; `tostring` prints `table: 0x…`. |
| **Indexing** | 1-based `b[i]` returns int `0..255` (`nil` out of range). Mutable fixed-length (Q1=A): `b[i] = v` writes `0..255` and raises on non-byte or out-of-range — never widens, never creates holes. Non-integer keys resolve methods via `bytes_metatable.__index = bytes`. | `t[i]` returns int `0..255` or `nil`. `t[i] = v` accepts any value: storing `-1`, `256`, `nil`, or `"x"` permanently widens the array to `i16` (2.125 B/byte) or `.value` (16 B/byte), or punches a hole that breaks `Table.byteRun()`. |
| **`#b`** | O(1) direct `b.len` field read in `opLen` (identical to `.string`). | O(1) fast path when gap-free; O(log n) `lengthSearch` once a hole exists. Always carries a slot-0 hole. |
| **Iteration** | `ipairs(b)` works directly via `iterableArg`/`iterableGetInt` in `src/stdlib/base.zig` (no separate `b:bytes()`). `pairs(b)` raises (matching strings; no hash keys). | `ipairs(t)`, `pairs(t)`, and `next(t, k)` all work out of the box. |
| **Equality (`==`)** | **Content equality**: `a.id == b.id` short-circuit, then `a.len == b.len and std.mem.eql(u8, a.bytes(), b.bytes())` in `valuesEqual` (`opEqNe` routes distinct-id `.bytes`/`.bytes` to `opEqNeSlow`, zero cost on ints/floats/strings/same-id). `rawequal(a, b)` stays identity (`id == id`). | **Identity equality** (`GcHeader.id`). Two byte arrays with identical contents are never `==`. Changing `==` on tables would break Lua table semantics; adding a hidden metatable creates a half-type in a table's skin. |
| **Table key (`t[b]`)** | Refused on write (Q4=B): `t[b] = v` raises a clear error (`table index is bytes`) on `Table.set`'s non-integer branch; `t[b]` naturally returns `nil` (as for `NaN`), costing nothing on other key types. | Keyed by identity (`GcHeader.id`); `{65} == {65}` is already `false`. |
| **`table.*` & `table.freeze`** | Refused with the standard clear bad-argument error (`bad argument #1 to 'table.freeze' (table expected, got bytes)`), as is `setmetatable(b, ...)`. `bytes` provides byte-safe `slice`, `concat`, `clone`, `copy`, `fill`, `pack`/`pack_into`/`unpack`. | All `table.*` functions run on byte arrays — including footguns (`table.insert(b, "x")` widens to 16 B/slot; `table.concat(b)` decimal-stringifies bytes into `"72105"`). |
| **GC accounting** | Exact byte-charged pacing via `Heap.string_debt` (charging `len / nominal_object_bytes` = `len / 256` units on creation and refunding in `destroyObject`, reusing doc 80 §3 verbatim). A 100 MB (100,000,000 B) buffer charges 390,625 units immediately. Zero impact on `Table` or JIT `astore_append`. | **0 bytes charged today.** A loop reading 100 MB files looks like 1 object per file and allocates gigabytes before the 1,024-object threshold fires. Charging `ArrayPart` bytes on `Table` requires deterministic charge/refund hooks across every alloc, grow, shrink, widen, deflate, restore, and native JIT `astore_append` path. |
| **Keyframes** | Raw length-prefixed bytes (`HeapByteBuffer`, `obj_type = 12`; tag 9 `HeapBytes` is internal `ByteBuf`, tag 10 is `HeapHostNative`, tag 11 is doc 93's `HeapRng`). Snapshot format **33 → 34**. **100 MB = 100.0 MB** on wire (1.00×). | `HeapTable` encodes every array slot as a 9-byte `SnapValue` (`tag: u8` + `payload: u64`): **100 MB = 900.0 MB** on wire (9×) plus a 900 MB `ArrayList(SnapValue)` during capture. Fixing this requires a special packed-u8 wire encoding in `HeapTable`, which still bumps the snapshot format. |
| **C & Rust APIs** | Adds `MH_BYTES = 8` to `mh_type`, `mh_bytes_new(vm, mh_str, &out)` and `mh_value_bytes(vm, v, &out)` (zero-copy `const uint8_t *ptr, size_t len` slice, identical to `mh_value_str`), and `Value::Bytes(Bytes)` in Rust (safe `to_vec`/`copy_into`/`len`/`is_empty`, `unsafe fn as_slice(&self) -> &[u8]`, and `vm.create_bytes(&[u8])`). O(1) at 100 MB. | Remains `MH_TABLE` / `Value::Table`. Embedders either make 100M `mh_table_get` FFI calls or rely on a fallible `mh_table_as_bytes` helper that fails whenever the table is not a gap-free `u8` run. |
| **wasm** | Pure Zig (`src/bytes.zig`, `std.crypto.sha2.Sha256`), zero `std.Io`/OS use (Rule Z-2). Works identically on `wasm32-freestanding`. | Already works on wasm32. |
| **Visualiser (`viz/`)** | Regenerate `viz/src/gen/generated.ts` from `schema/trace.json` and add `HeapByteBuffer` + `HeapSha256` cases in `viz/src/snapshot.ts` (`heapRefDisplay` showing e.g. `bytes[N]` with a short hex preview). | Renders as `table: 0x…`, and a large `HeapTable` materialises millions of JS `SnapValue` objects in the browser decoder. |
| **JIT (on hold)** | Recording aborts on `b[i]`/`b[i]=v`/`#b`/`b==b2`/`string.encode`/`string.decode` → tier-0 fallback (slower for ad-hoc per-byte Lua loops; see §3). Bulk native ops (`==`, `slice`, `hex`, `pack`/`unpack`, `sha256`, `decode`) run in Zig. | Already JIT-compiled via `.u8` lane (`aload` `movzx`, `astore`, `alen`, `sencode`, `sdecode`). |

### 2.2 Memory and time at 100 MB

Exact structural sizes at 100 MB (100,000,000 bytes) and measured baselines on
this machine (Linux x86-64, ReleaseFast; `io_read_all_bin` from doc 65 §9;
`proc.run` 102.4 MB capture from `io_write 25000` measured 2026-12-28).
Measured on Linux x86-64 (`-Doptimize=ReleaseFast`, median of 3 runs; baseline
measured on `2ad95842` before Phase 1, Option A measured after Phase 3, and
shipped SHA-256 measured with `-Dtarget=x86_64-linux` matching
`tools/mahina-cli.sh`):

| Metric (100 MB) | Before (`u8`-lane `Table`) | Option A (`ObjectType.bytes`) |
|---|---|---|
| **Live heap footprint** | **112.5 MB** (`initBytes`: 100 MB data + 12.5 MB presence bitmap + slot 0); **225 MB peak** during `string.encode` (`t.set` doubling); **1,600 MB** if widened to `.value` | **100.0 MB** exact payload + 32 B header (1.00×; `LargeBlockCache` allocates blocks > 64 MiB at exact size, 64-B aligned) |
| **Keyframe wire size** | **900.0 MB** (100M × 9 B `SnapValue`) | **100.0 MB** (+ 4 B length prefix) |
| **GC pacing units charged** | **0 units** (invisible until object count hits `next_gc`) | **390,625 units** (`100_000_000 / 256`) |
| **`io.open(..., "rb"):read("a")`** | **65.3 ms** (doc 65 §9: 63 ms) | **68.3 ms** median (warm 49.6 ms; 12.5% less RAM) |
| **`proc.run` 100 MiB (104.9 MB) capture** | **614 ms** | **165.8 ms** (3.7× faster; `stdout="null"` 30.8 ms) |
| **`string.encode(s)`** | **540.1 ms** | **31.6 ms** (17.1× faster) |
| **`string.decode(b)` (valid UTF-8)** | **643.4 ms** | **17.7 ms** (36.3× faster) |
| **`a == b` (equal 100 MB)** | **880.9 ms** tier-0 / **151.2 ms** JIT (Lua loop) | **15.2 ms** (`std.mem.eql`; 58× vs tier-0, 10× vs JIT) |
| **`bytes.sha256(b)` (native `-Doptimize=ReleaseFast`)** | N/A (`sha256sum` subprocess) | **46.9 ms** (2,130 MB/s; SHA-NI + AVX2) |
| **`bytes.sha256(b)` (shipped `-Dtarget=x86_64-linux`)** | N/A | **227.8 ms** (439 MB/s; Zig std software path) |
| **Real-script byte loops (`check-jit-boundaries` / `Rng.new` 50k)** | **1,851 ms** / **66.6 ms** tier-0; **1,938 ms** / **36.1 ms** JIT | **1,750 ms** (-5.5%) / **45.7 ms** (-31.4%) tier-0; **2,430 ms** (+25.4%) / **48.6 ms** (+34.7%) JIT *(confirming §3.2 pre-release JIT blocker)* |

### 2.3 Verdict and layout: Option A (`ObjectType.bytes`)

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

- **Ordinals and wire tags (renumbered after doc 93):**
  `ObjectType` (`src/object.zig`) assigns `bytes = 12` and `sha256 = 13`
  (after doc 93's `rng = 11`; wire tag 10 is reserved for `HeapHostNative`).
  `ObjectType.bytebuf` (ordinal 9) remains the internal native-activation
  scratch buffer and is never program-visible. On the keyframe wire,
  `HeapObject.obj_type` 10 is `HeapHostNative`, 11 is `HeapRng`, 12 is
  `HeapByteBuffer`, and 13 is `HeapSha256`, keeping `@intFromEnum(h.type)`
  1-to-1 with `HeapObject.obj_type`.
- **Types and metatables:** `Value.TypeName` (`src/value.zig`) adds `.bytes`
  (`type(b) == "bytes"`). A `sha256` hasher reports `type(h) == "userdata"`
  (matching `file`), with `__name = "SHA256"`. `Vm` holds two rooted shared
  metatables: `bytes_metatable` (`__index = bytes`, `__metatable = "bytes"`)
  and `sha256_metatable` (`__index = sha256_methods`, `__metatable = "SHA256"`),
  returned by `Vm.metatableOf` alongside `string_metatable` and
  `file_metatable`.
- **Table-key refusal (Q4=B):** `Table.set` (`src/table.zig:444`) already
  branches into `if (nk.isInt())` before touching `self.hash`. On the non-int
  path, `if (key.isHeap() and key.heapType() == .bytes) return Error.BytesTableKey;`
  rejects `t[b] = v` (including `t[b] = nil`, matching `NaN`) with the clear
  message `"table index is bytes"`. `opSetIndex`'s live-field fast path only
  matches keys already in `t.hash` (which never contains a `bytes` key), and
  `t[b]` reads miss `t.hash` and return `nil` — **zero extra instructions on
  reads or on any other key type**.
- **C ABI (`include/mahina.h`, `src/capi.zig`):** adds `MH_BYTES = 8` to
  `mh_type` and two functions mirroring `mh_string_new` / `mh_value_str`:
  - `mh_status mh_bytes_new(mh_vm *vm, mh_str data, mh_value *out);`
  - `mh_status mh_value_bytes(mh_vm *vm, mh_value v, mh_str *out);`
  (borrowed slice, valid under the existing `VALUE LIFETIME` rules until the
  next VM call, mutation, or GC).
- **Rust crate (`embed/rust/mahina/`):** adds `Value::Bytes(Bytes)` with
  safe `Bytes::to_vec(&self) -> Vec<u8>`, `Bytes::copy_into(&self, dst: &mut [u8]) -> usize`,
  `Bytes::len(&self) -> usize`, `Bytes::is_empty(&self) -> bool`,
  `unsafe fn Bytes::as_slice(&self) -> &[u8]` (caller must guarantee no guest
  mutation while the slice lives, since `Vm::eval(&self)` can mutate the
  buffer), and `Vm::create_bytes(&self, data: &[u8]) -> Result<Bytes>`.
- **Doc 92 built-in module name reservation:** adding `"bytes"` to
  `pkg_resolve.builtin_modules` (`src/pkg_resolve.zig`) claims the bare module
  name `bytes` globally: no project may `require("bytes")` for a local
  `bytes.mah`, and `mahina add`/`install` will refuse a dependency named
  `bytes`. Because Q2=A places SHA-256 under `bytes`, no second built-in module
  name is claimed.

### 2.4 Copy-at-call rule for mutable `bytes`

Because `bytes` is mutable (Q1=A), **any operation that retains a buffer's
bytes past the call MUST copy them before returning**, so a subsequent
`b[i] = v` immediately after the call cannot mutate data already handed to an
asynchronous or pending operation:

- **`aio.write(path, b)` and `aio.append(path, b)`:** `src/aio_host.zig:151`
  copies `data` via `self.gpa.dupe(u8, data)` inside `start()` before
  returning the task handle. Any fake/test host must copy on `start()` too.
- **`proc.spawn({ ..., stdin = b })` (and future `job:write_stdin(b)` in doc
  95):** `src/proc_host.zig:700` (`own_input = true`) copies `stdin` into the
  job before returning the job handle. Agreed with `@bold-whale` for doc 95.
- **Synchronous operations (`io` `file:write(b)`, `proc.run`, `proc.pipe`,
  `h:update(b)`, `b:copy(...)`):** finish reading/absorbing `b`'s bytes before
  returning, so no post-call mutation window exists. (`b:copy` uses `memmove`
  for overlap safety when `src == b`.)
- **C/Rust embedding:** `mh_bytes_new` copies host bytes into a new GC `Bytes`
  object; `mh_value_bytes` borrows a slice valid only until the next VM call,
  mutation, or GC (same `VALUE LIFETIME` contract as `mh_value_str`).

Every asynchronous/pending consumer (`aio.write`, `aio.append`, `proc.spawn`
with `stdin = b`) gets a dedicated test that mutates `b[1]` immediately after
starting the operation and asserts the written file / child stdin contains the
pre-mutation byte.

### 2.5 Interrupts and debugger pause on 100 MB natives

Existing long natives in `src/stdlib/` (`io.read("a")`, `string.rep`,
`string.reverse`, `string.upper`, `string.find`, `table.concat`) do not
suspend mid-call: interrupts (`Heap.requestInterrupt()`) and debugger pause
(`debug.Session.Flags.pause`) are checked at VM instruction prologues
(`src/interp.zig:6849`), JIT loop back-edges, and between native-activation
steps.

Among the new operations, those long enough to matter at 100 MB are:
- **`bytes.sha256(b)` and `h:update(b)`** (especially on the software SHA-256
  path in shipped builds),
- **`bytes.hex(b)` and `bytes.from_hex(s)`** (100 MB ↔ 200 MB scan/convert),
- **`string.decode(b, "replace")` / `b:decode("replace")`** (100 MB UTF-8
  repair scan),
- **linear 100 MB passes** (`a == b`, `slice`, `concat`, `clone`, `copy`,
  `fill`). (`json.encode` is already capped at `max_bytes = 16 MiB`.)

Policy:

- **Interrupts (`Heap.requestInterrupt()`, e.g. Ctrl-C):** non-catchable
  (`error.Interrupted`). In the compute-heavy loops (`bytes.sha256`,
  `h:update`, `bytes.hex`, `bytes.from_hex`, lossy `decode`, and multi-megabyte
  `==`), poll `if (vm.heap.interruptPending()) return error.Interrupted;` once
  per **1 MiB chunk** — zero cost below 1 MiB, millisecond Ctrl-C stop on
  100 MB+ inputs. (`h:update` runs on a local copy of the 105-byte `Sha256`
  state and writes it back on completion, so an interrupt never leaves `h`
  half-updated if the VM is later cleared and reused.)
- **Debugger pause (`debug.Session.Flags.pause`):** follows existing long
  natives — a pause must stop at a stoppable VM instruction to preserve exact
  replay step boundaries (doc 86 P2), so a pause requested during a single
  native call takes effect at the next instruction prologue immediately when
  the native returns. Streaming 64 KiB chunks in a Lua loop (`f:read(65536)` +
  `h:update(chunk)`) naturally hits a VM safepoint every 64 KiB for both
  interrupts and debugger pauses.

## 3. How the JIT meets `bytes`

### Release design (hold lifted 2026-12-29)

`guard_bytes` proves the heap subtype, never a table or a string. `blen`
reads the fixed length. `bload` and `bstore` take a 1-based integer index
(exact integral floats narrow as in tier 0). Guard bounds before accessing
storage, including the empty/null case. `bstore` additionally guards the
integer value in 0..255 before writing. Misses resume in tier 0 for nil or
a located error. Stores are ordered precise effects, never deferred: a
following alias read or decode must see the write, and a later exit must not
replay it. Indexing uses constant space, no allocation or helper calls.

`sencode` is a precise fresh **bytes** allocation, not a fresh table fact.
`sdecode` reads guarded bytes; the original single-argument builtin is strict.
Explicit modes are pinned by string identity or a nil guard; `aux` selects
strict (0) or replace (1). A mode change exits before decoding. Codec
helpers share tier-0 validation, copying, interning and byte debt; a decline
returns to tier 0 before any observable mutation. The wire gains four appended
ordinals, not a new record layout. The original audit below describes the
pre-release baseline, not the post-hold contract.

### Measurements (2026-12-29)

Exodus x86-64 ReleaseFast, same inputs at `52f9171f` (compact buffers,
recording disabled) and with lowering. Millions of retired user instructions,
minimum of two `perf stat` runs, including startup and trace compilation:

| `@bench` | Before JIT | After tier 0 | After JIT |
|---|---:|---:|---:|
| `bytes_load` | 1186.7 | 1020.4 | 69.7 |
| `bytes_store` | 1024.0 | 857.5 | 110.1 |
| `bytes_encode_stream` | 449.4 | 432.7 | 204.9 |
| `bytes_decode` | 360.2 | 355.8 | 194.9 |
| `bytes_boundary_scanner` | 9556.3 | 8669.4 | 8348.0 |
| `bytes_fuzz_seed_hash` | 875.3 | 752.1 | 244.8 |
| `bytes_encode` (alternating branch) | 455.7 | 439.0 | 528.8 |

The 78 existing rows had identical trace counts and machine-code sizes;
their summed JIT instructions changed by +0.00052%. The board measured
187,681 → 185,864 native compilation kilocycles across those rows. The new
traces cost compilation work: scanner 1,936 → 2,824 kilocycles, seed hash
309 → 521, load 0 → 291, store 0 → 551, decode 0 → 643 and alternating
encode 0 → 385. `just bench` (best of
five, ms, before JIT → after JIT; after tier 0 in parentheses) measured
load 64.5 → 3.7 (56.9), store 57.5 → 4.9 (50.1), stream encode 28.7 → 13.4
(27.4), decode 22.4 → 11.3 (22.6), seed hash 50.4 → 17.7 (45.9), scanner
649.8 → 672.5 (559.7), alternating encode 29.5 → 34.2 (28.7). The scanner
retires fewer instructions but does not show a wall-clock improvement.

The scanner invokes `tools/check-jit-boundaries.mah`'s tokenizer on fixed
source; the seed hash uses the real byte loop from before `tools/fuzz/rng.mah`
switched to `math.rng`. The last row exposes the precise-loop branch limit:
199,972 pre-encode guard exits in 400,000 iterations. Doc 89 §6.17 keeps
inline-effect loops out of exit-side linking; see `TODO.md`. The workload
stays in the suite alongside branch-free encoding.

### Original implementation (2026-12-28)

JIT feature work is on hold, so traces must stay **100% correct and
8-mode-identical** without adding new IR ops or nativegen lowerings.

### 3.1 Correctness audit — the ONE JIT change allowed

Every existing recorder entry point has been audited against `ObjectType.bytes`:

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
- **The ONE JIT change:** `src/stdlib/string.zig:2510-2511` currently marks
  `string.encode` and `string.decode` with `.recorded = .encode` / `.decode`,
  which emit `IrOp.sencode` (typed `.table, .fresh_table`) and `IrOp.sdecode`
  (`guard_table`). Drop `.recorded` on those two registry rows (or abort
  immediately in `recBSEncode`/`recBSDecode`) so `string.encode`/`string.decode`
  act as ordinary trace barriers. **Leave `IrOp.sencode`, `IrOp.sdecode`,
  `stralloc.sencodeRuntime`/`sdecodeRuntime`, and their direct IR/lowering
  tests (`src/nativegen_lowering_test.zig`, `src/tropt.zig`,
  `src/traceser_test.zig`) untouched** in the tree, tracked under Outstanding.

### 3.2 Plain statement of the loop cost and release condition

- A tight Lua loop indexing a `bytes` buffer (`for i = 1, #b do acc = acc +
  b[i] end`) will **abort trace recording** and execute on **tier-0** (`opGetIndex`
  with an inline `.bytes` fast path), whereas on a `.u8`-lane `Table` the same
  loop compiles to native `aload` (`movzx`) today.
- Bulk operations that previously required Lua loops (`equal`, `slice`,
  `concat`, `hex`/`from_hex`, lossy UTF-8 decode, `sha256`, fixed-width integer
  unpacking) move into native Zig where they outpace JIT'd Lua, while ad-hoc
  per-byte Lua loops regress to tier-0 speed until JIT lowers `bytes`.
- **Release condition (approved 2026-12-28):** native JIT lowering for `bytes`
  indexing (`guard_bytes`, `blen`, `bload`, `bstore`), `string.encode`, and
  `string.decode` **must land before the next release that contains doc 94**
  (recorded in Outstanding above and in `TODO.md`). Because no benchmark in
  `bench/` exercises `string.encode` or `string.decode`, Phase 3 will measure
  byte loops from real scripts (such as `tools/check-jit-boundaries.mah` and
  `tools/fuzz/rng.mah`) both before and after and include the figures in the
  implementation report.

## 4. Callers, consumers, and what changes

Every binary I/O and text↔bytes seam converges on `bytes`. Per Rule #8, there
is **no backwards-compatibility fallback** accepting plain tables where `bytes`
is expected; callers with a Lua table of integers convert explicitly with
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
    `string` or **`bytes`**, copying `data` at call time (§2.4). Plain tables
    are rejected.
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

The following contract is agreed with `@bold-whale` and stated identically in
`docs/design/95-process-jobs.md`:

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
   stdin). For asynchronous `proc.spawn` (and future `job:write_stdin`), the
   host copies `stdin` bytes at call time so mutating `b` afterwards cannot
   alter what the child receives (§2.4). Plain byte-array tables are no longer
   accepted (Rule #8).
4. **Effect-log & keyframe note**: returning `bytes` does not change
   `proc_run`'s wire format (`proc_run` already carries raw length-prefixed
   bytes). Effect format remains **14** for doc 94.

### 4.4 Explicit list of existing files that change

- **Core tests expecting tables from binary seams:**
  - `src/interp_io_test.zig` (`"rb"` reads checking `type == "table"`, `"wb"`
    writes passing `{ ... }`)
  - `src/interp_aio_test.zig` (`aio.read(..., "b")` and `aio.write(..., {…})`,
    plus post-call mutation test)
  - `src/interp_proc_test.zig` (`proc.run` tests passing `{ ... }` to `stdin`
    or asserting `type(r.stdout) == "table"`, plus `proc.spawn` post-call
    mutation test)
  - `src/interp_semantics_test.zig` (`string.encode`/`string.decode` table tests)
  - `src/stdlib/string.zig` unit tests for `sEncode`/`sDecode`
- **JIT e2e tests / fuzz shapes assuming `string.encode` returns a table:**
  - `src/interp_trace_test.zig` (e2e tests that called `string.encode`
    expecting a table — update to test tables separately and `bytes` parity;
    direct IR/lowering tests for `IrOp.sencode`/`sdecode` stay untouched per
    §3.1)
  - `tools/fuzz/shapes/{strings,mutate,mutate_runtime,mutate_tables,aliases}.mah`
    (shapes calling `table.freeze(string.encode(...))` or `setmetatable` /
    out-of-range stores on `string.encode(...)` switch to real tables for
    frozen-table tests, plus coverage of `bytes` operations and `table.freeze`
    refusal)
- **Language server (`src/lsp/`):**
  - `docs/lua-stdlib-inventory.csv` (comptime source of `src/lsp/stdlib_db.zig`):
    add `bytes.*` and `sha256:*` rows, flip `string.pack`/`packsize`/`unpack`
    to `excluded`, and update the descriptions/signatures of `string.encode`,
    `string.decode`, `io.open`, `file:read`, `file:write`, `aio.read`,
    `aio.write`, `aio.append`, `proc.run`, `proc.pipe`, `proc.spawn` to reflect
    `bytes`.
  - `src/pkg_resolve.zig`: add `"bytes"` to `builtin_modules` (shared verbatim
    by `src/lsp/modules.zig`).
  - `src/interp.zig`: `builtin_global_names` (passed as `known_globals` to the
    LSP in `src/main.zig`) automatically picks up `"bytes"`.
  - `src/lsp/stdlib_db.zig`, `src/lsp/library.zig`, `src/lsp/server.zig`:
    update/add unit tests covering `bytes.` member completion, hover on
    `bytes.pack` / `bytes.sha256` / `string.encode` / `io.open` / `aio.read` /
    `proc.run`, and signature help for `bytes.unpack` / `bytes.pack_into` /
    `json.encode`.
- **Benchmarks & CLI tools:**
  - `bench/stdlib/io_read_all_bin.lua` (comment only; `#b` works unchanged)
  - `tools/check-jit-boundaries.mah` (replace table byte accumulator with
    `b:slice` / `bytes.concat`)
  - `tools/fuzz/runner.mah`, `tools/test_fuzz_jit.mah` (drop `u32_le`/`u64_le`/
    `make_u32_le`/`make_u64_le`/`copy_zeroing`, use `b:unpack`/`bytes.pack`/
    `b:pack_into`/`==`/`bytes.sha256`)
  - `tools/hashgate.mah`, `tools/test_hashgate.mah`, `tools/bench_profile.mah`,
    `tools/jit_board.mah`, `tools/glue-census.mah`, `tools/junit-merge.mah`,
    `tools/test_bench_tools.mah`, `tools/test_jit_boundaries.mah`,
    `bench/run.mah`, `bench/embed/{run,tracecall}.mah`, `tools/lib/fs.mah`,
    `tools/lib/init.mah` (migrate off `tools/lib/{bytes,digest,json_fmt}.mah`)
- **Docs:** `docs/lua-stdlib-inventory.csv`, `docs/differences-from-lua.md`,
  `docs/design/06-strings-and-bytes.md` (follow-up note pointing to doc 94),
  `TODO.md` (JIT release blocker + removing retired gaps).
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

### 5.1 Constructors, operations, and methods — one name, one meaning

All functions live in the `bytes` module (which is also `bytes_metatable.__index`).
**No argument-type sniffing:** every method has one fixed signature, so
`bytes.f(b, ...)` and `b:f(...)` are always the exact same call. Constructors
and format-only helpers take no receiver `b`. Iteration uses `ipairs(b)` (no
redundant `b:bytes()`).

| Function / method | Behaviour |
|---|---|
| `bytes.new(n [, fill])` | New `n`-byte buffer (`n >= 0`), filled with `fill` (`0..255`, default `0`). |
| `bytes.from_table(t)` | New `bytes` from dense `t[1..#t]` of integers `0..255` (raises on non-byte). |
| `bytes.from_hex(s)` | Parse hex string (upper/lower, ASCII whitespace ignored; raises on odd digits or non-hex). |
| `bytes.concat(...)` | Concatenate any number of `bytes` values into one new `bytes` in a single allocation (`..` stays text-only; strings convert explicitly via `s:encode()`). |
| `bytes.pack(fmt, ...)` | Pack values according to `fmt` into a new `bytes`. |
| `bytes.packsize(fmt)` | Return exact byte size of a fixed-size format string (raises on variable-length `s`/`z`). |
| `bytes.pack_into(b, pos, fmt, ...)` / `b:pack_into(pos, fmt, ...)` | Pack values according to `fmt` directly into `b` starting at 1-based `pos`, returning `next_pos`; alignment is relative to buffer start (matching `unpack`), and total size/args are validated before writing so an overflow raises without modifying `b`. |
| `bytes.unpack(b, fmt [, pos])` / `b:unpack(fmt [, pos])` | Unpack values from `b` starting at 1-based `pos` (default `1`, negative from end; alignment relative to buffer start, matching Lua 5.4), returning `v1, ..., vk, next_pos`. |
| `bytes.slice(b [, i [, j]])` / `b:slice([i [, j]])` | Copy subrange `i..j` (1-based inclusive, negative from end, clamped like `string.sub`) into a new `bytes`. |
| `bytes.clone(b)` / `b:clone()` | Copy `b` into a fresh `bytes` (equivalent to `b:slice(1, #b)`). |
| `bytes.hex(b)` / `b:hex()` | Lowercase hex `string` (`2 * #b` ASCII chars). |
| `bytes.decode(b [, mode])` / `b:decode([mode])` | Same as `string.decode(b [, mode])` (`"strict"` or `"replace"`). |
| `bytes.to_table(b)` / `b:to_table()` | Materialise a plain Lua array `{ b[1], ..., b[#b] }`. |
| `bytes.fill(b, byte [, i [, j]])` / `b:fill(byte [, i [, j]])` | Fill range `i..j` in place with `byte` (`0..255`); returns `b`. |
| `bytes.copy(b, dst_pos, src [, src_i [, src_j]])` / `b:copy(dst_pos, src [, src_i [, src_j]])` | Copy bytes from `src` (`bytes`, overlap-safe `memmove` when `src == b`) into `b` starting at 1-based `dst_pos`; raises if out of bounds; returns `b`. |
| `bytes.sha256(data)` / `b:sha256()` | One-shot SHA-256 over `bytes` or `string`, returning a 32-byte `bytes` digest (§6). |
| `bytes.sha256_new()` | New incremental SHA-256 hasher object (§6). |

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
- **Floats:** `f` (IEEE-754 binary32), `d` and `n` (IEEE-754 binary64); NaN is
  canonicalised on pack to positive quiet NaN (`0x7fc00000` / `0x7ff8000000000000`).
- **Byte runs:**
  - `cN`: fixed `N`-byte `bytes` (zero-padded on pack if shorter, raises if
    longer; unpacks as a `bytes` of length `N`; pack accepts `bytes` or
    `string`)
  - `s[n]`: length-prefixed `bytes` with `n`-byte unsigned length (`n` in
    `1..8`, default `4`, fixed — never `size_t`)
  - `z`: NUL-terminated `bytes` (pack rejects embedded NUL; unpack returns
    `bytes` up to NUL)
- **Padding & alignment:** `x` (one zero byte), `Xop` (align to `op`; `X` may
  not follow `X`), `![n]` (max alignment `n`, power of 2 in `1..16`; bare `!`
  without `n` is rejected as host-dependent; default max alignment is `1`,
  i.e. packed). Effective alignment (`min(natural_align, max_align)`) must be
  a power of 2 (e.g. `<!4 i3` raises, matching Lua 5.4). Alignment offsets in
  both `unpack` and `pack_into` are computed relative to the start of the
  buffer (offset 0), so `b:pack_into(pos, fmt, ...)` and `b:unpack(fmt, pos)`
  always round-trip and match Lua 5.4 `string.unpack`.

Example in `tools/fuzz/runner.mah`:
```lua
local ver = raw:unpack("<I4", 1)
local has_root, owners_len, pos = raw:unpack("<BI4", start_pos)
local copy = raw:clone()
copy:pack_into(seq_start, "<I8", 0)
```

## 6. SHA-256 (one-shot and incremental streaming)

SHA-256 lives under `bytes` (Q2=A) and is a **pure, deterministic function**
backed by Zig 0.17.0's `std.crypto.sha2.Sha256` (`lib/std/crypto/sha2.zig`):

- **No host effect:** never touches `HostSystem` or the effect log; works in
  embedded VMs with `system = 0` and on `wasm32-freestanding`.
- **One-shot (Q3=A):** `bytes.sha256(data)` accepts `bytes` or `string` (UTF-8
  bytes) and returns a **32-byte `bytes`** digest (`bytes.sha256(x):hex()`
  gives the 64-char lowercase hex string).
- **Incremental streaming** (for inputs too large to hold in memory — e.g. a
  multi-GB file or a streaming `proc` pipe):
  ```lua
  local h = bytes.sha256_new()
  while true do
      local chunk = f:read(65536) -- or await job:read_stdout(65536)
      if not chunk then break end
      h:update(chunk)             -- accepts bytes or string; returns h
  end
  local raw = h:digest()          -- 32-byte bytes; non-destructive
  local hex = h:hex()             -- 64-char lowercase hex; non-destructive
  local h2  = h:clone()           -- O(1) copy of the 105-byte state
  ```
- **Non-destructive finalization:** `:digest()` and `:hex()` copy the 105-byte
  `Sha256` state struct before calling `.final(&out)`, so calling `:hex()` does
  not corrupt or close `h` (matches Python `hashlib.sha256`).
- **Keyframe serialization (`HeapSha256`, `obj_type = 13`):**
  `std.crypto.sha2.Sha256`'s entire state is four plain fields (`s: [8]u32`,
  `buf: [64]u8`, `buf_len: u8`, `total_len: u64` — 105 bytes total, zero heap
  allocations). Serializing those 105 bytes in `schema/trace.json` guarantees
  that a keyframe captured mid-stream restores and resumes byte-identically.
- **Hardware vs. software path in shipped builds:** Zig's `sha2.zig:240`
  selects x86 SHA-NI + AVX2 at **compile time** (`comptime
  builtin.cpu.hasAll(.x86, &.{ .sha, .avx2 })`). Release binaries built by
  `tools/mahina-cli.sh` pass plain `-Dtarget=x86_64-linux` (baseline x86-64),
  so shipped releases execute the **software** SHA-256 path. Phase 2 will
  measure 100 MB on both a native ReleaseFast build and a `-Dtarget=x86_64-linux`
  ReleaseFast build and report both figures before making any optimisation
  decision.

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
  - **No trailing newline** (Q5=A): callers writing files append `"\n"`.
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
- **Sparse-table memoization guard (`enc.sparse`):**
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
| `tools/fuzz/runner.mah` (`u32_le`, `u64_le`, `all_zero_range`, `copy_zeroing`) | **Deleted** | `raw:unpack("<I4", pos)`, `raw:unpack("<I8", pos)`, `raw:clone()` + `copy:pack_into(seq_start, "<I8", 0)` |
| `tools/test_fuzz_jit.mah` (`make_u32_le`, `make_u64_le`) | **Deleted** | `bytes.pack("<I4", ...)`, `bytes.pack("<I8", ...)` |

*Note on `tools/lib/digest.mah`:* `EMPTY_SHA256`, `pick_hash_cmd`,
`parse_hex_digest`, `sha256_bytes`, `sha256_string`, and `sha256_file` all
disappear immediately with doc 94. `pipe_sha256` (used by `tools/hashgate.mah`
to hash `io_write`'s 100 MB stdout without holding it all in memory) disappears
once doc 95's streaming `job:read_stdout()` lands.

## 9. Phasing

Synced on top of `e2254063` (packages + doc 93, `effect_format_version = 15`,
`snapshot_format_version = 33` → `34`; `ObjectType.bytes = 12`, `sha256 = 13`),
each phase is its own commit with tests in `~/Projects/lune-shadow-bytes`:

1. **Phase 1 — `bytes` core + `pack`/`pack_into`/`unpack` + keyframes + JIT
   barrier:** `src/bytes.zig`, `src/stdlib/bytes.zig`, VM opcodes, table-key
   refusal (Q4=B), GC byte-debt, disable `sencode`/`sdecode` recording (only
   JIT change), `schema/trace.json` + regenerated codecs + `viz/src/snapshot.ts`,
   `pkg_resolve.builtin_modules`.
2. **Phase 2 — SHA-256:** `std.crypto.sha2.Sha256` one-shot + incremental
   heap object (`HeapSha256`), interrupt polling, and native vs.
   `-Dtarget=x86_64-linux` 100 MB timing measurements.
3. **Phase 3 — Lossy UTF-8 + seam convergence + LSP:** `string.encode`/`decode`,
   `io`, `aio`, `proc` (with post-call mutation tests), `docs/lua-stdlib-inventory.csv`,
   `src/lsp/` tests, `docs/differences-from-lua.md`, tests, fuzz shapes, and
   before/after real-script byte loop measurements.
4. **Phase 4 — C and Rust APIs:** `MH_BYTES`, `mh_bytes_new`, `mh_value_bytes`,
   Rust `Value::Bytes` + `just embed-test`.
5. **Phase 5 — `json.encode(v [, opts])`:** `indent`, `sort_keys`, `sparse`
   cache guard, unit & parity tests.
6. **Phase 6 — Tools cleanup:** delete `tools/lib/{bytes,json_fmt}.mah`, trim
   `tools/lib/digest.mah` / `tools/lib/init.mah` and manual unpackers, update
   `TODO.md`, and run full gates (`just test`, `just embed-test`, `just hashgate`,
   `zig build wasm`, `viz` tests & build, `just fuzz 0-49 --variants`).

## 10. Questions (all decided 2026-12-28)

Kept with their original neutral options so the reasoning stays visible:

- [x] **Q1 — Mutability of `bytes`.**
  - **Option A (mutable fixed-length buffer):** `b[i] = v`,
    `b:pack_into(pos, fmt, ...)`, `b:fill`, and `b:copy` mutate in place with
    zero allocation.
  - **Option B (immutable bytes value):** `b[i]` is read-only; all changes
    produce a new `bytes` via `bytes.pack`, `bytes.concat`, or `b:slice`.
  - **Decided: Option A** (mutable with fixed length; async/pending consumers
    copy at call time, §2.4).

- [x] **Q2 — Where `sha256` lives.**
  - **Option A (under `bytes`):** `bytes.sha256(data)` and `bytes.sha256_new()`,
    claiming only `"bytes"` under doc 92.
  - **Option B (new `crypto` module):** `crypto.sha256(data)` and
    `crypto.sha256_new()`, claiming a second built-in module name `"crypto"`.
  - **Decided: Option A** (under `bytes`).

- [x] **Q3 — Return value of one-shot `sha256(data)`.**
  - **Option A (32-byte `bytes`):** `bytes.sha256(data):hex()` for hex; raw
    32-byte digest directly without hex-decoding.
  - **Option B (64-char lowercase hex `string`):** matches `sha256sum` directly.
  - **Decided: Option A** (32-byte `bytes`).

- [x] **Q4 — Using `bytes` as a table key (`t[b] = v`).**
  - **Option A (identity-keyed by `GcHeader.id`):** matches Lua tables/userdata
    with `__eq`.
  - **Option B (rejected as a table key):** `t[b] = v` raises (like `nil` and
    `NaN`); `t[b]` returns `nil`, with zero cost on other key types.
  - **Decided: Option B** (refused on write with a clear error; reads return
    `nil`).

- [x] **Q5 — `json.encode` trailing newline when `indent` is set.**
  - **Option A (no trailing `"\n"`):** consistent with compact `json.encode`,
    Python `json.dumps`, and JS `JSON.stringify`.
  - **Option B (append `"\n"` when `indent` is set):** matches
    `tools/lib/json_fmt.mah`.
  - **Decided: Option A** (no trailing newline).
