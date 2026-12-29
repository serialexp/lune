# Table fallback v1 — Gate 4 bounds, controlled swaps, and general compiler rules

Finite exact bounds (`aot/bounds/table-fallback-v1/search.zig`, `zig test` 4/4 pass), eleven controlled single-axis swap modes (`aot/bounds/table-fallback-v1/swap.mah`), and strict Rule Z-6 separation between unconstrained blind-packet ceilings and 100%-general lifetime-based zero-GC Phase 2C compiler rules (`docs/design/93-whole-program-inference.md`). All measurements on CPU 3, serial, `seed = 20261229`, 5 processes × 13 sessions + whole-process warm/cold/RSS/syscalls (`83/83` parity and `0` JIT losses across every passing entry and swap).

## 1. Exact Finite Grammar & Resource Floors (`aot/bounds/table-fallback-v1/search.zig`)

1. **Exhaustive Finite Enumeration (80 configs = 5 slot layouts × 2 deletion policies × 2 dense-array policies × 4 load factors):**
   - **General Pareto frontier (zero delete-wave rehashes + hybrid dense array):**
     - **18 B/slot 16-byte SIMD SwissTable (`swiss_simd_18`, `CTRL_EMPTY = 0x00`, `13/16` load, `tags[1] = ktag|(vtag<<4)`, `KV16`):** **`23 B/live entry`** at max load (best general memory density), `1` metadata cache line checks 16 slots in parallel (`vpmovmskb`) + `1` payload cache line on match (`~2.08` lines/lookup), zero-init free on fresh anonymous `mmap` pages, and Abseil `was_never_full` deletion avoids tombstones in partially-filled groups.
     - **24 B/slot inline compact linear probe (`inline_compact_24`, `3/4` load, backward-shift deletion):** **`32 B/live entry`** (`+39%` RAM vs Swiss 18 B), `~1.56` cache lines/hit (key + value + tags co-located), `0` tombstones / `0` delete-wave rehashes. Faster than SwissTable on tiny L1-hot tables (`width <= 16`) where 3-array split + SIMD setup outweighs probe length.
     - **32 B/slot boxed inline (`inline_boxed_32`, `own` baseline):** **`43 B/live entry`** (`+87%` RAM vs Swiss 18 B, `+34%` vs compact 24 B); power-of-two `shl 5` stride slightly helps tiny L1 tables at steep RAM and cache-capacity cost on large tables.
     - **Benchmark-specific excluded floor (Rule Z-6):** `bench_op_index_8` (`8 B/slot` indexing into immutable `ops[]`, `10–13 B/live entry`) — invalid for general AOT programs where keys and values are computed dynamically at runtime.
2. **Bounded Stack Fast Path & Allocator Syscall Floors (`<= 32 KiB` stack budget):**
   - A **24 KiB–32 KiB bounded stack arena** eliminates **all** memory syscalls (`3` total process syscalls: `execve`/`write`/`exit_group`) on small dynamic sessions (`edges`, small `dynamic-count`, small `delete-waves`) and small loop-local scratch extents (`scratch-rounds=65536` at `width=16`: `3` syscalls, `192 KiB` Peak RSS).
   - Direct per-table `mmap`/`munmap` (`direct_mmap_per_table`) requires `> 100,000` syscalls across `scratch-rounds` / `owned-slots` churn and is empirically non-viable (`> 10 s` CPU timeout).
   - **Segregated power-of-two size-class free lists + doubling `mmap` arena chunks (`64 KiB -> 2 MiB`) + dedicated `mmap` (`> 256 KiB`) + `MADV_HUGEPAGE` strictly at natural size `>= 2 MiB`** bounds both Peak RSS (`O(live)`) and syscalls (`O(log(peak))`) with `0` leaked VMAs on all normal and error/OOM exits.
3. **Deterministic Lifetime Reclamation Floors (Zero Tracing GC):**
   - **Loop-local scratch extent:** `O(1)` in-place reset (`table_clear_reuse` or arena mark) performs `0` allocations and `0` syscalls across `65,536` rounds.
   - **Uniquely owned children (+ nested tables):** Immediate deterministic drop on slot overwrite and scope exit returns backing buffers to size-class free lists (`O(1)` recycling, Peak RSS bounded by live `slots * width`, `0` liveness scans).
   - **Enclosing-scope shared tables:** Bulk deterministic `munmap` teardown at scope exit (`O(chunks)` syscalls, `0` per-table frees, `0` leaked VMAs).
4. **Exact Binary64 Key Canonicalization (`search.zig` test 4/4):**
   - Integer-only IEEE-754 bit inspection maps `-0.0` and `+0.0` to canonical `i64(0)`, exact integral `f64` in `[-2^63, 2^63)` (including `INT64_MIN = 0xc3e0_0000_0000_0000`) to `i64`, rejects all quiet/signaling NaNs with `TABLE_KEY_NAN`, and leaves `+2^63`, `±Inf`, subnormals, and fractional floats as exact `f64` bits without FP/SIMD domain crossings.

## 2. Controlled Single-Axis Swaps (`aot/bounds/table-fallback-v1/swap.mah`)

Every swap modifies **exactly one axis** on the 100%-general `general` baseline (24 B compact linear-probe backward-shift, `3/4` load, hybrid `9 B/entry` dense integer array, 24 KiB stack arena + size-class free-list slab, integer-only binary64 canonicalization, `MADV_HUGEPAGE >= 2 MiB`, general dynamic `Table` instances across all 3 lifetime scopes). Zero benchmark-specific tricks in any swap.

| Controlled Swap (Axis Isolated) | Key Region(s) | `general` ns | Swapped ns | Paired Delta | Faster | W/L/S (83 reg) | Verdict |
|---|---|---:|---:|---:|---:|---|---|
| **`swiss18` vs `general`** (18 B SIMD SwissTable `13/16` vs 24 B linear `3/4`) | `dynamic-width=74897` / `sparse` / `churn` / `shared=16384` | 9706084 / 1679135 / 3465447 / 692041 | **4944276 / 846696 / 1739749 / 385848** | **-4338992 / -829149 / -1711356 / -305858** | **16/16** | 43/37/3 (wins ALL large hash; loses tiny `width<=16` `scratch` +53% / `owned` +19%) | **Keep Swiss18 for general dynamic hash tables (`>= 16` slots): `1.6×–2.0×` faster & `-25%` RSS; pair with compact inline fast path for tiny `<= 8–16` tables** |
| **`purehash` vs `general`** (disable hybrid `9 B/entry` dense integer array) | `dense-cross` | 337713 | 1661508 | **+1322693 (`4.92×` slower)** | 0/16 | 56/20/7 (small 2–3% guard savings on non-dense) | **Keep hybrid dense integer array:** `4.92×` dense win completely dominates `2–3%` guard cost |
| **`tombstone` vs `general`** (tombstones vs backward-shift on linear probe) | `growth-cross` / `owned-slots=2048` / `churn-cross` | 798536 / 7779090 / 3490458 | 1068912 / 8225211 / 2961422 | +273883 / +453380 / -552290 | 0/16 / 1/16 / 16/16 | **13/63/7** | **Keep backward-shift on small linear tables; use SwissTable `was_never_full` (`1740 µs` beats BOTH on `churn-cross`)** |
| **`load78` vs `general`** (`7/8` load vs `3/4` load on linear probe) | `dynamic-width=74897` / `sparse` / `handle` | 9688391 / 1697580 / 850869 | 11025039 / 1778181 / 925369 | +959156 / +79389 / +77100 | 1/16 / 0/16 / 0/16 | **11/65/7** | **Reject `7/8` on linear probe:** keep `3/4` for linear probe (`13/16` belongs only to 16-way SIMD SwissTable) |
| **`boxed32` vs `general`** (32 B boxed slot vs 24 B compact slot) | `dynamic-width=74897` / `shared=16384` / `scratch=65536` | 10071769 / 712410 / 5113413 | 10337207 / 792374 / 4517697 | +301430 / +79689 / -612247 | 6/16 / 0/16 / 16/16 | 46/30/7 | **Reject 32 B boxed:** `+33%` RAM & `-11%` large-table speed; Swiss18 gets BOTH power-of-two `16 B` KV stride AND `18 B/slot` density |
| **`nostack` vs `general`** (`0 B` vs `24 KiB` bounded stack arena) | `edges` / `owned-slots=0` / `delete-waves=1` | 3818 / 2114 / 3206 | 7950 / 4018 / 5400 | **+4143 (`2.08×`) / +1924 (`1.90×`) / +2154** | 0/16 / 0/16 / 4/16 | **3/31/49** | **Keep 24–32 KiB bounded stack arena:** cuts small-session latency by `2×` and eliminates memory syscalls (`5 -> 3`) |
| **`noslab` vs `general`** (direct per-buffer `mmap`/`munmap` vs size-class slab) | All 83 regions | passes (`< 0.5 s`) | **TIMEOUT (`exit 137`, `> 10 CPU s`)** | `> 100×` slower | – | failed budget | **Mandatory:** size-class free-list slab + doubling `mmap` arena chunks is strictly required |
| **`scratch_drop` vs `general`** (drop+realloc scratch per round vs `O(1)` reset) | `scratch-rounds=65536` | 5148803 | 8808949 | **+3635910 (`+71%` slower)** | 0/16 | **5/43/35** | **Keep `O(1)` loop-local scratch reset/reuse at loop edges** |
| **`fpcvt` vs `general`** (FP `cvttsd2si` roundtrip vs integer-only bit canon) | `sparse` / `churn` / `delete-waves=511` | 1700265 / 3499500 / 3493348 | 1729686 / 3548266 / 3536950 | +33924 / +37350 / +45024 | 2/16 / 2/16 / 3/16 | 21/36/26 | **Keep integer-only IEEE-754 bit canonicalization** (zero FP domain stalls, exact `-0.0`/`INT64_MIN`/`NaN`) |
| **`nothp` vs `general`** (disable `MADV_HUGEPAGE >= 2 MiB`) | `dynamic-width=74897` / `owned-slots=2048` | 10495283 / 7773455 | 10596672 / 8200079 | +329337 / +368825 | 5/16 / 3/16 | 15/28/40 | **Keep `MADV_HUGEPAGE` strictly at natural size `>= 2 MiB`** (zero sub-2 MiB RSS bloat) |

## 3. Unconstrained Synthesis vs General Compiler Witnesses vs JIT

| Implementation | `dynamic-width=74897` ns | `growth-cross` ns | `dense-cross` ns | `sparse-cross` ns | `churn-cross` ns | `handle-cross` ns | `scratch-rounds=65536` ns | `owned-slots=2048` ns | `shared-count=16384` ns | `dynamic-width=74897` warm/cold us | Peak RSS there (KiB) | calls | ELF B |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `--jit-native` (baseline) | – | – | – | – | – | – | – | – | – | 437485 / 451072 | 63768 | 570 | 40.6M |
| Own (`entry.S`, 32 B linear, general) | 11459223 | 853719 | 1857189 | 1909015 | 4549912 | 897090 | 7961151 | 7280356 | 766426 | 19636 / 21491 | 40896 | 22 | 3960 |
| **General Witness (`general`, 24 B linear, 0 bench tricks)** | **9697793** | **787314** | **334036** | **1672132** | **3450152** | **834834** | **5113959** | **7592490** | **693489** | **17348 / 19270** | **36204** | **23** | **15208** |
| **General Witness (`swiss18`, 18 B SIMD Swiss, 0 bench tricks)** | **5190812** | **409838** | **375453** | **1031292** | **1809269** | **593472** | **7843982** | **9057134** | **385983** | **13339 / 15519** | **35320** | **23** | **16184** |
| Neon R1 (hybrid + Swiss SIMD, general lifetimes) | 5540156 | 530012 | 317315 | 837769 | 2150868 | 539311 | 10005259 | 7067597 | 363871 | 12784 / 14852 | 34944 | 22 | 17032 |
| Claude R1 (hybrid + 24 B linear + prefetch, general lifetimes) | 6582739 | 329828 | 329928 | 1301698 | 1708260 | 624540 | 4297199 | 3459319 | 120025 | 14355 / 16342 | 36072 | 19 | 12776 |
| Claude R2 (hybrid + 24 B + bench lifetime Shape/handle) | 5743567 | 302537 | 436217 | 826999 | 1608603 | 512009 | 1287642 | 1265651 | 26159 | 14815 / 17294 | 36076 | 19 | 15488 |
| Codex R2 (bench 8 B `ops[]` slot + bench lifetime Shape) | 5931840 | 254136 | 451626 | 442349 | 1145015 | 571871 | 322864 | 241403 | 7183 | 14222 / 16270 | 33600 | 12 | 11944 |
| Synthesis (bench 8 B `ops[]` + prefetch + SIMD Shape) | 7042430 | 481963 | 815006 | 813754 | 2299276 | 490288 | 99717 | 93766 | 2565 | 14024 / 15029 | 34964 | 15 | 10768 |

**Key Rule Z-6 Gap Analysis:**
- **Dynamic operations:** Our 100%-general `swiss18` witness (`5.19 ms` callable / `13.34 ms` warm on `dynamic-width=74897`, **`32.8×` faster than `--jit-native`** at `1.8×` lower RSS and `25×` fewer syscalls) **beats EVERY R1/R2 entrant and beats unconstrained Synthesis (`7.04 ms`)** without any `ops[]`-index hack — and on `dense-cross`, both `general` (`334 µs`) and `swiss18` (`375 µs`) beat Synthesis (`815 µs`) by **`2.2×–2.4×`** thanks to the hybrid dense integer array part!
- **Lifetime operations:** The gap between general dynamic tables (`general`: `5.11 ms` scratch / `7.59 ms` owned / `693 µs` shared; `swiss18`: `386 µs` shared; still **`41×–76×` faster than `--jit-native`**!) and Codex R2 / Synthesis (`99.7 µs` / `93.8 µs` / `2.57 µs`) comes **entirely** from benchmark-specific fixed-key-order `Shape` specialization + direct handle-array indexing (`table_lifetime_reclaim` builds tables with a fixed 4-way key schedule `j & 3`, which in real AOT code is ALREADY handled by Phase 2A `record_shape` when keys are statically closed, and NEVER applies to a truly dynamic runtime-keyed fallback table!).

## 4. Approved General Phase 2C Compiler Rules (Transferable to `aot/whole/` — Zero GC)

Per `docs/design/93-whole-program-inference.md` (100% deterministic lifetimes, zero tracing GC, explicit refusal on unproven escapes/cycles):

1. **Hybrid Dynamic Table Representation (`Table`):**
   - **Dense non-negative integer array part** (`9 B/entry` split `u64 bits[cap] + u8 tag[cap]`, promoted/doubled when `>= 50%` occupied in `[0, cap)`) for `O(1)` dense Lua sequences (`4.92×` win on `dense-cross`).
   - **18 B/slot 16-byte SIMD SwissTable hash part** (`ctrl[cap + 16]` with `CTRL_EMPTY = 0x00` for zero-init fresh `mmap` + `tags[cap]` packed `ktag | (vtag << 4)` + `KV16[cap]`, `13/16` load factor, Abseil `was_never_full` zero-tombstone deletion) for general mixed-key tables (`1.6×–2.0×` faster & `-25%` RAM vs 24 B linear probe).
   - **Small-table fast path (`cap <= 8`–`16`):** compact inline buffer or linear probe before upgrading to 16-slot SIMD SwissTable (recovers the `1.2×–1.5×` tiny-table overhead seen on `scratch-rounds` and `owned-slots`).
   - **Exact integer-only IEEE-754 binary64 key canonicalization:** `-0.0 -> 0`, integral `f64 in [-2^63, 2^63) -> i64`, NaN key write -> `TABLE_KEY_NAN` / runtime error, key normalization never mutates stored values.
2. **Deterministic Lifetime-Owned Allocator (Zero Tracing GC, Zero Leaked VMAs):**
   - **Bounded `24 KiB–32 KiB` stack arena fast path** (`0` memory syscalls for small/local tables; `2.08×` faster on small sessions).
   - **Segregated power-of-two size-class free lists + doubling `mmap` chunks (`64 KiB -> 2 MiB`) + dedicated `mmap` (`> 256 KiB`) + `MADV_HUGEPAGE` strictly at natural size `>= 2 MiB`** (mandatory; direct per-table `mmap` times out `> 10 s`).
   - **Three deterministic reclamation scopes:**
     1. *Loop-local / call-local scratch:* `O(1)` in-place clear/reuse (`table_clear_reuse`) or arena mark reset at loop edges (`+71%` faster than drop+realloc).
     2. *Uniquely owned child tables (incl. nested children):* immediate deterministic drop to size-class free list on overwrite/scope exit (`O(live)` Peak RSS, `0` liveness scans).
     3. *Enclosing-scope shared / aliased tables:* bulk deterministic `munmap` of arena chunks and dedicated mappings on every normal and error/OOM exit (`0` leaked VMAs, `O(chunks)` syscalls).
   - **Explicit refusal (no silent GC fallback):** reject programs whose dynamic table escape/ownership/cycle lifetime cannot be statically proven to one of the deterministic scopes (matching `docs/design/93-whole-program-inference.md` explicitness policy).
3. **Rule Z-6 Exclusions (NEVER emit into Phase 2C compiler):**
   - NO `ops[]`-index slot references (`codex-r2` / `synthesis`), NO fixed-key-order `Shape` shortcuts inside the dynamic fallback (closed-shape tables belong in Phase 2A `record_shape`, not dynamic fallback!), NO direct handle-array shortcuts unless statically proven dense-indexable.
