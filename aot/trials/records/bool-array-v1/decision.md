# Gate 4 Decision Record — `bool-array-v1`

- **Cohort:** `bool-array-v1` (dynamic 3-state boolean sequences: bulk fill, strided sweeps, dynamic growth/holes/border, multi-round scoped churn)
- **Frozen packet:** `TASK.md` (`1989049f985bbe09f121e3df92874db558ee4f4a3e883cd69f72940031371dcf`), `bool_arr.h` (`a147c1d15c9aea3f502f332b4e7e0bbffd15a6eeaad542186dd45f534624e6e5`)
- **Pinned reference VM:** `/home/bart/Projects/cli-number-v1-trial-runs/gate1-vm/mahina` (`95d357f227346b07384ea296eb7f8457f2f3b0e5fb278b0f08cc2554c37d15e7`), GCC `13.3.0`, Zig `0.17.0`, Linux x86-64-v3, pinned logical CPU 3.
- **Paid provider request budget:** **5 / 5** used (`claude-r1`, `agy-r1`, `claude-r2`, `agy-r2`, `synthesis`; `0` retries, `0` Grok; `codex` recorded unavailable due to 7-day quota exhaustion).
- **Exact Zig proofs:** `aot/bounds/bool-array-v1/search.zig` — **`6 / 6` tests pass** (`zig fmt --check` clean).

---

## 1. Blind Trial & 100%-General Witness Summary

| Candidate | Round / Role | Status | `.text` (<=12288) | `.rodata` (<=4096) | Parity | JIT Losses | vs `own` (W/L/S) | Notes |
|---|---|---|---:|---:|---|---:|---|---|
| `own` (`entry.S`) | Gate 1 ref | Accepted | `4,590 B` | `0 B` | 58/58 | 0 | baseline | 1-byte dense + AVX2 fills + `bins[22]`, `9.77x–35.88x` warm |
| `claude-r1` | Gate 2 R1 | Rejected (`resource`) | `17,852 B` | `32 B` | — | — | — | Exceeded `12,288 B` `.text` budget |
| `agy-r1` | Gate 2 R1 | Accepted | `9,152 B` | `696 B` | 58/58 | 0 | `41/12/5` (`sib=0.0000`) | Planar 2-bit `{u64 p,t}` + 1-bit dense churn; lost `dyn-ops` to 1-byte `own` |
| `codex` | Gate 2/3 | Unavailable | — | — | — | — | — | 7d quota 100% exhausted |
| `claude-r2` | Gate 3 R2 | Accepted | `10,393 B` | `680 B` | 58/58 | 0 | `41/14/3` (`sib=0.0208`) | Packed 2-bit + AVX2 `vpshufb` tally; contained 2 packet shortcuts (block dir, churn template) |
| `agy-r2` | Gate 3 R2 | Rejected (`resource`) | `28,064 B` | `384 B` | — | — | — | Exceeded `12,288 B` `.text` budget + packet shortcuts |
| `synthesis` | Gate 4 | Rejected (`resource`) | `16,767 B` | `96 B` | — | — | — | Exceeded `12,288 B` `.text` budget; contributed AVX2 `vpsllvq` sweep & 64-bit probe cache |
| **`general`** (`b3d7c03b…`) | **Gate 4 witness** | **Accepted (100%-general)** | **`10,934 B`** | **`32 B`** | **58/58** | **0** | **`41/12/5` (`sib=0.0000`)** | **Zero packet shortcuts; `8.93x–121.01x` warm, `11.78x–111.80x` cold vs `--jit-native`; RSS `192–5,184 KiB` vs JIT `3,160–11,924 KiB`; `11/11` high-size `audit2` pass** |

Key pairwise results for `general` (`old = baseline, new = general`, 16 AB/BA pairs on CPU 3):
- **`general` vs `own`:** `W/L/S = 41/12/5`, `sib = 0.0000` (`general` beats 1-byte handwritten asm `own` by `3.76x–11.96x` on bulk, `2.24x–3.83x` on strided, and `8.60x–13.37x` on physical churn; `own` keeps a small ~14%–16% edge on tight scalar `dyn-ops` loop scheduling).
- **`general` vs `agy-r1`:** `W/L/S = 36/8/14`, `sib = 0.0690` (`general` beats `agy-r1` by `2.60x` on physical churn via AVX2 `vpsllvq` 1-bit sweeps and `1.54x–1.77x` on `dyn-ops`).
- **`general` vs `claude-r2`:** `W/L/S = 19/36/3`, `sib = 0.0000` — note `claude-r2` wins ONLY the regions accelerated by its rejected Rule Z-6 packet shortcuts (`ba_bulk_fill` block directory + `ba_round_churn` single template) plus `dyn-sparse-jump`/`stride-n=524288`, whereas 100%-general `general` beats `claude-r2` on ALL `dyn-ops=14563..131072` (`1.21x–1.31x`), `dyn-holes-refill` (`1.78x`), `dyn-multi-16` (`1.25x`), `stride-multi-16` (`1.35x`), and `stride-multi-64` (`1.19x`).

---

## 2. Controlled Single-Axis Runtime Swaps (CPU 3, `swaps.tsv`)

Every swap modifies **exactly one axis** of `general/entry.c` and is scored on CPU 3 across all 58 regions (16 AB/BA pairs) plus whole-process wall time, peak RSS, binary `.text`/ELF size, and `mmap` syscall counts (Rule Z-0):

| Swap (`old = general, new = swap`) | Axis Tested | AB/BA `W/L/S` (`L` = `general` wins) | `sib` | Key Callable Ratios (`swap / gen`) | Key Whole-Process Impact (Speed / RSS / `mmap`) | Decision |
|---|---|---|---:|---|---|---|
| `swap-boxed9-bulk-stride` | Packed 2-bit -> `boxed9` (9 B) on bulk & stride | `1 / 38 / 19` | `0.0222` | `bulk-64K: 119.64x`, `bulk-2M: 53.22x`, `stride-3: 34.19x`, `stride-512K: 13.96x` | `bulk-2M: 190->5642us (29.7x)`, RSS `384->17472 KiB (45.5x)` | **Admit `B1`** |
| `swap-1byte-bulk-stride` | Packed 2-bit -> 1-byte dense on bulk & stride | `3 / 31 / 24` | `0.0000` | `bulk-64K: 41.43x`, `bulk-2M: 16.16x`, `stride-3: 12.05x`, `stride-512K: 5.32x` | `bulk-2M: 190->1362us (7.2x)`, RSS `384->1920 KiB (5.0x)`, `bulk-64K: 0->1mm` | **Admit `B1`** |
| `swap-boxed9-dyn` | 1-byte dense -> `boxed9` (9 B) on dynamic ops | `7 / 17 / 34` | `0.0000` | `sparse: 8.23x`, `dyn-14K: 2.15x`, `multi-16: 1.98x`, `dyn-131K: 1.84x` | `dyn-131K: 1668->2171us (1.30x)`, RSS `+500 KiB`, `4->7mm` | **Admit `B1`/`B2`** |
| `swap-2bit-dyn` | 1-byte dense -> packed 2-bit on dynamic ops | `15 / 13 / 30` | `0.0000` | `dyn-14K: 1.20x`, `holes: 1.24x`, `dyn-131K: 1.08x`; **BUT** `sparse: 0.40x`, `multi-16: 0.86x` | `dyn-131K: 1668->1702us`, RSS `5184->4992 KiB`, `4->2mm` | **Pareto split `B1`/`B2`** |
| `swap-1byte-churn` | 1-bit dense -> 1-byte dense on proved-dense churn | `6 / 14 / 38` | `0.0000` | `churn-512r: 15.21x`, `suffix-holes: 13.59x`, `vary-large: 11.13x` | `churn-512r: 153->1257us (8.2x)`, `churn-262K: 0->1mm` | **Admit `B3`** |
| `swap-scalar-fill` | AVX2 256-bit `vmovdqu` fill -> scalar 64-bit fill | `3 / 46 / 9` | `0.0000` | `bulk-64K: 1.55x`, `false-only: 1.35x`, `bulk-2M: 1.22x`, `churn-512r: 1.09x` | `bulk-2M: 190->212us`, `.text` cost only `256 B` | **Admit `B4`** |
| `swap-scalar-stride` | AVX2 `vpsllvq` periodic masks -> scalar strided loop | `7 / 33 / 18` | `0.0000` | `churn-512r: 35.58x`, `vary-large: 25.00x`, `multi-16: 9.30x`, `stride-512K: 8.64x` | `churn-512r: 153->2757us (18.0x)`, `stride-512K: 161->947us (5.9x)`, `.text` cost `1,179 B` | **Admit `B5`** |
| `swap-linear-border` | Incremental `bins[22]`+cache -> O(cap) linear scan | `7 / 15 / 36` | `0.0102` | `dyn-131K: 152.75x`, `holes: 54.23x`, `multi-16: 31.72x`, `sparse: 17.66x` | `dyn-131K: 1668->49417us (29.6x)` | **Admit `B6`** |
| `swap-per-round-mmap` | 16 KiB stack-first + slab reuse -> per-call/round `mmap` | `0 / 38 / 20` | `0.0000` | `churn-512r: 13.17x`, `hole1: 10.69x`, `suffix-holes: 5.99x`, `bulk-64K: 4.41x` | `churn-512r: 153->1088us (7.1x)`, `0->488 mmaps`! | **Admit `B7`** |

---

## 3. Admitted 100%-General Compiler Rules (`B1–B7`)

All seven admitted rules are **100% general** (Rule Z-6), mechanically grounded in `swaps.tsv` and `aot/bounds/bool-array-v1/search.zig` (`6/6` proofs), and require zero knowledge of any benchmark or task structure:

### `B1` — Packed 2-Bit 3-State Boolean Sequence Representation (`00=nil, 01=false, 10=true`)
- **Proof condition (`u_proof.zig`):** An owned, non-escaping integer-keyed table whose stored values are statically proved to be strictly `{nil, bool}` (`ValueType ⊆ {nil, bool}`), with integer keys only (`1 <= k`), no string/metatable keys, and not aliased to a mixed-type table.
- **Layout:** `0.25 B/elem` (32 elements per `u64` word, 128 elements per 256-bit AVX2 vector). Encoding `00=nil, 01=false, 10=true` (state `11` unreachable) gives exact `present = popcnt(w)`, `true = popcnt(w & 0xAAAA...)`, `false = present - true`, and AVX2 `vpshufb + vpsadbw` counting at 128 elements/vector.
- **Empirical justification:** Beats `boxed9` by `13.96x–119.64x` callable (`29.7x` whole-process, `45.5x` RSS), beats 1-byte dense by `3.76x–11.96x` on bulk/strided (even vs handwritten AVX2 asm `own`), fits `65,536` elements on a 16 KiB stack slab with `0` syscalls, and beats 1-byte on sparse huge jumps (`2.50x`) and multi-table L1 pressure (`1.16x`).

### `B2` — Dense 1-Byte Specialization for Compact Scalar-Only Dynamic Boolean Sequences
- **Proof condition:** Same `{nil, bool}` integer-keyed table proof as `B1`, when the table is NOT targeted by any recognized bulk-fill or strided-sweep loop and is accessed predominantly via scalar per-element `get_i`/`set_i` with compact single-table working set (or when `B1` is not selected for a scalar-only dynamic sequence).
- **Layout:** `1 B/elem` (`0=nil, 1=false, 2=true`), single-uop byte store `mov [base + idx - 1], reg` with zero RMW forwarding stalls (`16,384` elements on 16 KiB stack).
- **Empirical justification:** `swap-2bit-dyn` revealed an exact Pareto frontier: 1-byte beats packed 2-bit by `1.08x–1.24x` on dense scalar streams (`dyn-ops=14563..131072`, `dyn-holes-refill`, `dyn-border-hole1`), while beating `boxed9` by `1.71x–8.23x` and `9x` RSS. Packed 2-bit (`B1`) remains strictly better whenever bulk/strided loops, sparse jumps, or multi-table memory pressure are present.

### `B3` — Dense 1-Bit Truth Bitset for Statically-Proved Non-Nil Dense Boolean Sequences
- **Proof condition:** Integer-keyed boolean table where every index `1..n` is proved initialized to a non-nil boolean (`false`/`true`) before read, and no `nil` writes occur inside `[1..n]` (optional suffix truncation `live_n` allowed).
- **Layout:** `0.125 B/elem` (64 elements per `u64`, 256 elements per 256-bit AVX2 vector; `131,072` elements on 16 KiB stack with `0` syscalls). `#t` is O(1) (`live_n`); `true_count = popcnt(w)`.
- **Empirical justification:** `swap-1byte-churn` proved `11.13x–15.21x` callable (`7.45x–8.22x` whole-process) speedup over 1-byte dense and `8x` smaller footprint (`72x` smaller than `boxed9`).

### `B4` — AVX2 `vmovdqu` 256-Bit Bulk Contiguous Fill Lowering
- **Proof condition:** Numeric `for i = start, stop, 1 do t[i] = const_bool_or_nil end` over a `B1`/`B2`/`B3` boolean sequence with loop-invariant value and no aliasing reads inside the loop.
- **Lowering:** Broadcast pattern (`val * 0x5555...` for 2-bit, `0` or `~0` for 1-bit, `val * 0x0101...` for 1-byte) with masked first/last word + 256-bit `vmovdqu` interior loop (`128` / `256` / `32` elements/store).
- **Empirical justification:** `swap-scalar-fill` regressed `46/58` regions (`1.09x–1.55x`) at only `256 B` `.text`.

### `B5` — AVX2 `vpsllvq` + `vpminud` Periodic Bitmask Strided Sweep Lowering (`2 <= step <= 64`)
- **Proof condition:** Numeric `for i = start, stop, step do t[i] = const_bool_or_nil end` over a `B1` (2-bit) or `B3` (1-bit) boolean sequence with loop-invariant `step >= 2` (checked dynamically `step <= 64`, scalar fallback for `step > 64`) and loop-invariant value.
- **Lowering:** Compute 64-bit base mask `m0` via doubling shifts (`m0 |= m0 << t`), 4-lane phase offsets `ov`, branchless vector mask generation `vpsllvq(vm, ov)`, masked blend, and branchless modular phase advance `vpminud(ov - vsub, ov + vadd)`. Edge vectors blended via variable-shift edge masks.
- **Empirical justification:** `swap-scalar-stride` regressed `33/58` regions by `5.44x–9.30x` on 2-bit strided sweeps and `25.00x–35.58x` on 1-bit dense sweeps (`5.9x–18.0x` whole-process), for only `1,179 B` `.text`. Proven exact for ALL `step in 2..64` in `search.zig`.

### `B6` — Incremental `bins[22]` + O(1) Contiguous Prefix + 64-Bit Probe-Filter Border Cache (`#t`)
- **Proof condition:** Applies generally to ALL owned dynamic integer-keyed tables (`B1`/`B2` and general dense tables) supporting Mahina's exact `#t` border semantics.
- **Mechanism:** Maintain `bins[22]` (`bin = 32 - clz(idx)`) and `count` branchlessly (`delta = now_p - was_p`), track `max_present` + `max_exact` for O(1) contiguous `#t`, and record `seen_mask |= 1ULL << (k & 63)` during binary search so unchanged non-contiguous `#t` queries return cached `border` in O(1). For bulk/strided scans, fuse `P` threshold checks into the single-pass tally and skip search when `present_count == n`.
- **Empirical justification:** `swap-linear-border` regressed by `17.66x–152.75x` callable (`29.6x` whole-process). Proven exact across all `2^14` subsets + 10,000 adversarial mutations in `search.zig`.

### `B7` — Stack-First 16 KiB Small Slab + Round-Scoped Slab Reuse
- **Proof condition:** Owned, non-escaping boolean table whose lifetime is scoped to a function or outer loop iteration (`u_proof.zig` static ownership/lifetime proof, zero GC).
- **Mechanism:** Allocate small tables on a demand-zeroed 16 KiB stack slab (`0` syscalls up to `65,536` elems in `B1`, `16,384` in `B2`, `131,072` in `B3`), overflowing to on-demand `mmap` only above the stack cap, and hoist/reuse a single slab across outer loop iterations (`O(1)` syscalls independent of round count, unmapped deterministically on scope exit and error paths).
- **Empirical justification:** `swap-per-round-mmap` scored **`0 / 38 / 20` (ZERO wins anywhere!)**, regressing `churn-512r` by `13.17x` (`0 -> 488 mmaps`), `dyn-border-hole1` by `10.69x`, and `bulk-med-65536` by `4.41x`.

---

## 4. Explicitly Rejected Shortcuts & Out-of-Budget Designs (Rule Z-6 / Rule Z-0)

The following techniques appeared in blind or synthesis submissions and are **explicitly REJECTED** — none may enter `aot/whole/`:

1. **Shared uniform block directory (`ba_bulk_fill`, `claude-r2` & `synthesis`):** exploits explicit `fill_count <= 32` range list instead of general loop lowering.
2. **Single round-invariant churn template + prefix rank table (`ba_round_churn`, `claude-r2` & `synthesis`):** skips executing per-round loops by exploiting the packet's fixed stride progression.
3. **Backward sweep condition scan + unmaterialized L1 tile streaming (`ba_strided_sweep`, `synthesis`):** exploits post-sweep read-only query stream (`query_count <= 2048`) and alters `ENOMEM` behavior.
4. **Coordinate-compressed fill evaluation & closed-form O(1) single-sweep formula (`agy-r2`):** packet-specific algebraic shortcuts; also exceeded `.text` budget (`28,064 B`).
5. **Over-budget unrolling / multi-specialization (`claude-r1` `17,852 B`, `agy-r2` `28,064 B`, `synthesis` `16,767 B`):** violates code-size discipline (`<= 12,288 B`).

---

## 5. Gate 5 Readiness (HARD STOP Before Compiler Edits)

Gates 1–4 for `bool-array-v1` are complete and recorded. **Zero edits** have been made to `aot/whole/**`, `aot.zig`, `src/**`, `aot/trials/ledger.tsv`, `aot/trials/images.tsv`, `aot/periodic/`, or `unified-pipeline-v1` records. Awaiting steering approval before Gate 5 implementation of `B1–B7` inside the unified `aot/whole/u_*.zig` pipeline.
