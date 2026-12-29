# Table fallback v1 — Phase 2C Gate 5A + Gate 6 Seal Record (Freeze #2)

Base `5ffd0a0f` (`experiment/aot`, post-Phase 2B seal `abf9b897` + `14dedc26` and Phase 2C Gate 4 `5ffd0a0f`).
- **Status:** **SEALED** — Freeze #2 passed independent unseen private holdout scoring (`--preset table-fallback-v1`: **43/43 PASS**, `10/10` timed + `33/33` boundary/error checks, `0` refusals, `0` wrong outputs, `0` `JIT PROCESS FAILURE`s, `0` non-blocking private regressions; warm **`1.25×–4.66×`**, cold **`1.26×–4.83×`** vs `--jit-native`, Peak RSS **`1.7×–407.7×`** smaller, syscalls **`5–42`** vs `59–1,419`), sealed atomically in `seal.tsv` and `aot/trials/ledger.tsv` with zero compiler drift from Freeze #2.
- **Freeze #2 digests:**
  - Safe `aot-compile`: `6ab6173b60ed2bdbab80d521e8968785a93a90e01afa61b6574e185d5d4344e1` (14,542,024 B)
  - ReleaseFast `aot-compile-peer`: `d2774fb6739d8a40958592bb0b76106d5ef6eff1170998ab985fdbd3ebd29011` (16,522,960 B)
  - `candidate.tsv`: `e62542a323dfa77dab437ae6bdc605250a23ab3ff3b753f60a821b4ec39a9ae4` (2,784 lines = header + 2,783 rows)
  - `private.tsv`: `053d10f9d7f5612eedcd5c1abc58a368ec6dd100ab3fffa17a88853c39e77922`
  - `private.sha256`: `095324dd26e62b6a6e89da54ee558b8e33bbb924156e212335f1f8de0759df66`
  - External attestation commit (`../aot-open-corpus`): `c7959647c4ff4926da9be4b5e7751ee952f56547` (`attest/table-fallback-v1/{private.tsv,private.sha256}`)
- **Archived Freeze #1 (`../table-fallback-v1-trial-runs/rejected-1/gate5-candidate/`, `SHA256SUMS` verified `OK`):**
  - Safe `49128fbed774869a6cd088f8778af960f707a0ce897870ad4ee3e0bb39ea3f0e`, Fast `bd96d0474773a4a0d7ebb3204e426a0e5d5b2557e882bd13dfee8cf011974491`, `candidate.tsv` `e71a350f7e3739702627047fc62d14f0c3fd46b84c84f268be3a31b143c10140`.
  - Freeze #1 hit 43/43 correctness & compilation PASS on unseen private holdout (9/10 timed beating JIT by `1.70×–4.64×`), blocked only by 1 timed workload (`hybrid_fallback`, 0.92× vs JIT) plus 2 non-blocking RSS regressions (`reclaim_replace` #2, `identity_aliasing`). All 3 general gaps are fixed in Freeze #2.
- **Inventory delta vs `aot/trials/ledger.tsv`:** `2,460 -> 2,783` declarations (`+323` new `table_fallback*` declarations, `1` modified `fn.compile.compile` narrow dispatch hook, `0` removed, `0` unintended edits to sealed Phase 1 / Phase 2A / Phase 2B or untrialed legacy declarations).
- **Zero drift on pinned examples:** all 9 `aot/trials/images.tsv` examples (`dirty`, `frames`, `interest`, `inventory`, `oscillator`, `random`, `seating`, `sensors`, `survey`) emit **byte-for-byte identical ELFs** across Safe, Fast, `previous` (`6befd274…`), and pinned digests.

## General compiler rules implemented (`bounds.md` §4 — 100% lifetime-based, zero GC)

Implemented in isolated modular files (`aot/whole/table_fallback*.zig`), routed through a narrow dispatch hook in `aot/whole/compile.zig` after sealed Phase 1 (`dense_loop` / `dense_alloc`), Phase 2A (`record_shape`), and Phase 2B (`call_closure`) passes:

1. **Hybrid dynamic table representation (`64 B` stable `TableHeader`):**
   - Stable handle/identity (`==` / `~=`, usable as a key in another dynamic table, surviving backing growth/rehash without changing handle identity).
   - **Dense integer array part** (`9 B/entry` split `u64 bits[cap] + u8 tag[cap]`, promoted/doubled when `>= 50%` occupied across power-of-2 buckets, matching exact Mahina `src/table.zig` logical `#t` extent semantics: `ext_size`, `ext_hashed`, `ext_thresh` tracked directly in the `64 B` header with `migrateFromHash` + binary-search border fallback).
   - **18 B/slot SwissTable hash part** (`u8 ctrl[cap+16] + u8 ktag[cap] + u8 vtag[cap] + u64 kbits[cap] + u64 vbits[cap]` with `AVX2` `vpmovmskb` 16-wide probing, `7/8` load cap, `6`-slot inline micro-table fast path on creation before first hash growth, tombstone reuse on insert, exact Lua/Mahina float-to-int key canonicalization `-0.0 -> 0`, integer-valued floats -> `i64`, `NaN` key write rejection with `"table index is NaN"` and read -> `nil`).
   - **Canonical interned string keys & full UTF-8 `#s`:** static string literals plus runtime string operations carry `(ptr, len, hash)` descriptors with byte-equality comparison and UTF-8 codepoint counting for `#s`.
2. **Whole-program deterministic lifetime & arena ownership (`table_fallback_proof.zig`, `table_fallback_alloc.zig`):**
   - **100% lifetime-based, zero tracing GC** (`docs/design/93-whole-program-inference.md` policy).
   - **Class A — Loop-local & helper-local non-escaping scratch tables (including identity-compared probes):** proved non-escaping per loop iteration or helper invocation -> single hoisted stack-allocated `TableHeader` + inline `6`-slot micro-table + `reset-in-place` (`table_clear_reuse`) across iterations/calls (`0` heap/mmap syscalls, `O(1)` RSS even at 1M+ nested iterations). Soundly preserves distinct fresh handles whenever a scratch table is loop-carried (`prev ~= p`), simultaneously live (`p1 ~= p2`), or escaping.
   - **Class B — Acyclic owned tables & bounded-lifetime containers (including uniquely-owned parent overwrite & factory-returned child tables):** proved acyclic handle-store graph (no `T ->* T` reference cycle via static table-site points-to reachability). Owning containers live in monotonic `TableArena` chunks (`1 MiB` `mmap` bump slabs for headers + backing buffers) with deterministic drop/overwrite/scope-exit reclamation: `parent[idx] = fresh` (direct or via `fresh_factory_return` local helper, including post-store field mutations on `fresh`) immediately drops evicted uniquely-owned child tables (`table_drop_backing` + slab reuse), while soundly disabling `owns_children` whenever any alias survives overwrite (`keep = parent[i]`, multi-slot alias, self-overwrite, captured child, or reading `old.val` after `parent[i] = fresh`). Verified `O(1)` steady-state RSS and exact VMA balance via `/proc/self/maps`.
   - **Explicit refusal of unproved dynamic lifetimes / cycles:** any program with a potential handle-reference cycle (`t.self = t` or mutual `a.b = b; b.a = a`), escaping upvalue/unknown lifetime, metatable/rawget/rawset/pairs/next/coroutine/pcall is cleanly refused (`UnprovedTableLifetime` / `UnsupportedOperation`) rather than leaking or fabricating a tracing GC.
3. **Hot-loop integer specialization, GP register caching, branchless floor `%`/`//`, and dense-array hoisting (`table_fallback_proof.zig`, `table_fallback_emit.zig`, `table_fallback_fault.zig` — Freeze #2):**
   - **Flow-sensitive per-loop liveness & value-kind facts (`loop_in_facts`, `loop_live_in`, `loop_live_out`, `PcFacts`):** separates `pf.upval_written` (`set_upval` writes) from `pf.captured` (populated at `.closure` + subsequent writes), eliminating false `m_table` pollution of earlier temporary uses of a later-captured register slot.
   - **GP-only `LoopRegCache` + alias-safe dense array hoisting:** caches the loop counter (`rbx`), hottest loop-carried accumulator (`r13`, prioritized over loop limit), and up to one hoisted alias-safe dense array `(arr_buf, arr_cap)` in `r14`/`r15` (or 2 additional GP loop slots) with zero GP<->XMM cross-domain stalls. Fault stubs restore `r13/r14/r15` from `print_save_off` before flushing output.
   - **Integer-specialized inner loop versioning (`emitSpecLoop` on integer `for_prep` path):** preheader `tag_i64` entry guards + unbounded 256-bit `spec_i64` / `spec_written` / `spec_live_out` tracking + mid-loop `deopt` stubs flushing exact architectural state to `orig_labels[pc]`. Eliminates tag stores/checks on stack-backed `i64` temps, applies straight-line `in_rax_reg` forwarding (with commutative `+`/`*` swap), and applies read-before-write tag elision (`cmp tag, 1; je done`) on hoisted dense `i64` `set_index` overwrites.
   - **100% branchless exact Lua floor `%` and `//`:** both compile-time positive constant divisors (`emitIntDivModConst`) and loop-hoisted positive runtime divisors (`emitIntDivModHoisted`, using a 32-byte `div_cache` slot with precomputed power-of-2 mask `d - 1` or `computeMagicU64` reciprocal) lower via `sar/xor/sub` + `mul` + `cmove`, exact for all signed `i64` including `minInt(i64)` and negative dividends with zero hardware `idiv` and zero sign-branch mispredictions (and exact division-by-zero fault parity when `d == 0`).
4. **Adaptive allocation & zero-copy fault discipline (`table_fallback_rt.zig`, `table_fallback_fault.zig`):**
   - Inline micro-table (`<= 6` keys, `192 B` backing or stack-promoted for Class A) avoids `mmap` for small tables; large backing buffers use `mmap` with `MADV_HUGEPAGE` strictly at `>= 2 MiB` (no small-table RSS bloat) and immediate `munmap` on grow/drop.
   - Exact Mahina error parity on `NaN` table index, `nil` table index, non-table indexing, non-callable call, arithmetic/bitwise/`#` type faults, integer division/modulo by zero, and missing/invalid `tonumber` conversions (verified against pinned tier-0 VM across `aot/whole/test.mah`, `aot/whole/test_tables.mah` Tests #1–#15, `aot/whole/table_fallback_test.zig` 163/163 Zig tests, and `aot/cost/test_source.mah`).

## Freeze #2 Targeted Before/After Verification (CPU 3)

| Repro workload (args) | Freeze #1 | Freeze #2 | `--jit-native` | Freeze #2 vs JIT |
|---|---|---|---|---|
| `hybrid_dense_sparse` (`4096,1000,12345`) | 39.40 ms (0.82×) | **10.49 ms / 192 KiB** | 31.13 ms / 4,602 KiB | **2.97× warm (3.07× cold), 24.0× RSS** |
| `hybrid_dense_sparse` non-pow2 (`4093,1000,12345`) | — | **15.44 ms / 192 KiB** | 30.99 ms / 4,602 KiB | **2.01× warm, 24.0× RSS** |
| `parent_overwrite_direct` (`1024,64,12`) | 33.73 ms / 38,868 KiB | **4.14 ms / 576 KiB** | 31.10 ms / 5,970 KiB | **7.51× warm (7.60× cold), 10.4× RSS** |
| `parent_overwrite_factory` (`1024,64,12`) | 495.83 ms (legacy) | **4.49 ms / 576 KiB** | 26.72 ms / 6,104 KiB | **5.95× warm, 10.6× RSS** |
| `nested_identity_scratch` (`200,5000`) | 285.69 ms / 313,316 KiB | **25.72 ms / 192 KiB** | 45.77 ms / 4,562 KiB | **1.78× warm (1.80× cold), 23.8× RSS** |

## Gate 5A — Public, unrelated & open-corpus transfer results (CPU 3)

Measured on CPU 3 (`../table-fallback-v1-trial-runs/score5.DAeJQh0J/`, 9 reps warm + 9 cold + 9 compile, validated via `aot/trials/score.mah`: **`SCORE_CHECK_OK losses=0`**, **`0` `JIT PROCESS FAILURE`s**, **`18/18` Safe == Fast byte-identical ELFs**).

| Workload (args) | Suite | Cand warm ms | Cand cold ms | JIT warm ms | JIT cold ms | Speedup warm / cold | Cand RSS KiB | JIT RSS KiB | ELF B | Syscalls |
|---|---|---:|---:|---:|---:|---|---:|---:|---:|---:|
| `tbl_dense_growth` (`262144`) | public | 4.120 | 4.054 | 9.481 | 12.423 | **2.3× / 3.1×** | 6,436 | 7,406 | 23,496 | 23 |
| `tbl_sparse_hash` (`65536`) | public | 3.223 | 3.464 | 9.162 | 11.814 | **2.8× / 3.4×** | 3,782 | 13,952 | 22,284 | 20 |
| `tbl_mixed_keys` (`65536`) | public | 5.038 | 5.184 | 15.616 | 16.865 | **3.1× / 3.3×** | 4,216 | 13,988 | 26,365 | 26 |
| `tbl_delete_churn` (`16384,8`) | public | 3.605 | 3.679 | 13.242 | 14.762 | **3.7× / 4.0×** | 1,152 | 7,848 | 25,711 | 15 |
| `tbl_handle_graph` (`16384`) | public | 1.701 | 2.308 | 4.997 | 6.340 | **2.9× / 2.7×** | 6,784 | 13,812 | 24,423 | 25 |
| `tbl_dynamic_width` (`65536`) | public | 11.737 | 12.305 | 70.463 | 70.746 | **6.0× / 5.7×** | 39,992 | 37,590 | 25,017 | 73 |
| `tbl_loop_scratch` (`200000`) | public | 4.277 | 4.316 | 18.936 | 20.087 | **4.4× / 4.7×** | **192** | 4,512 | 23,430 | **3** |
| `tbl_closures_shared` (`32768`) | public | 0.597 | 0.631 | 0.797 | 1.809 | **1.3× / 2.9×** | **192** | 4,598 | 28,245 | **3** |
| `tbl_hybrid_dense_sparse` (`4096,1000,12345`) | public | 10.487 | 10.523 | 31.132 | 32.265 | **3.0× / 3.1×** | **192** | 4,602 | 34,747 | **9** |
| `tbl_parent_overwrite` (`1024,64,12`) | public | 4.140 | 4.186 | 31.098 | 31.815 | **7.5× / 7.6×** | **576** | 5,970 | 29,514 | **11** |
| `tbl_identity_scratch` (`200,5000`) | public | 25.723 | 25.652 | 45.771 | 46.275 | **1.8× / 1.8×** | **192** | 4,562 | 21,815 | **3** |
| `interest` (`10000`) | unrelated | 0.082 | 0.164 | 0.589 | 1.648 | **7.2× / 10.0×** | 192 | 4,096 | 143,704 | 4 |
| `random` (`10000`) | unrelated | 0.068 | 0.119 | 0.526 | 1.505 | **7.7× / 12.6×** | 192 | 4,026 | 143,552 | 4 |
| `inventory` (`400000`) | unrelated | 0.955 | 1.176 | 1.892 | 3.072 | **2.0× / 2.6×** | 3,072 | 5,590 | 9,177 | 6 |
| `growing_replaced_tables` (`65536`) | open-corpus | 3.553 | 3.808 | 4.938 | 5.866 | **1.4× / 1.5×** | 8,100 | 9,104 | 27,372 | 47 |
| `mixed_key_kinds` (`65536`) | open-corpus | 9.270 | 8.346 | 23.289 | 30.767 | **2.5× / 3.7×** | 4,216 | 13,724 | 25,912 | 26 |
| `lists_of_lists` (`131072`) | open-corpus | 12.041 | 11.695 | 143.085 | 153.349 | **11.9× / 13.1×** | 46,352 | 52,950 | 24,317 | 82 |
| `short_lived_values` (`131072`) | open-corpus | 22.348 | 22.655 | 32.779 | 32.893 | **1.5× / 1.5×** | **2,640** | 4,864 | 27,817 | 20 |

### Non-blocking metric report notes (`score.mah`: `0` blocking regressions, `12` informational reports)
- `tbl_dense_growth` (`tier0 peak_bytes`: `5.76 -> 6.59 MB`) and `growing_replaced_tables` (`tier0 peak_bytes`: `7.34 -> 8.29 MB`): power-of-2 dense-array growth temporarily maps the new `9 B/entry` backing before `munmap`-ing the old one; `candidate` still beats `--jit-native` RSS (`7.58 MB`, `9.32 MB`) and cuts legacy `previous` RSS by `7.6×` / `5.1×` while running `13.4×` / `15.7×` faster than `previous`.
- `tbl_handle_graph` (`previous peak_bytes`: `6.18 -> 6.95 MB`): `TableArena` chunk granularity (`1 MiB` slab rounding); `candidate` cuts JIT RSS by `2.0×` (`14.14 MB`), syscalls `87 -> 25`, ELF `154 -> 24 KB`, and runs `2.3×` faster than `previous` / `2.9×` faster than JIT.
- `tbl_dynamic_width` (`tier0`/`jit peak_bytes`: `36.04/38.49 -> 40.95 MB`): transient growth-copy peak across `65,536` nested tables; `candidate` cuts legacy `previous` RSS by `7.1×` (`289.38 MB`), syscalls `196,770 -> 73`, and runs `30.1×` faster than `previous` / `6.0×` faster warm than JIT.
- `tbl_sparse_hash`, `tbl_loop_scratch`, `tbl_hybrid_dense_sparse` (`previous compile_ns`: `+1–99 µs`, within `166–233 µs` / spread): whole-program lifetime proof + int-specialized codegen replaces legacy codegen, cutting ELF size by `4.6×–6.8×` and runtime by `1.9×–87.2×` vs `previous`.
- `tbl_identity_scratch` (`previous warm/cold_ns`: `21.46/21.60 -> 25.72/25.65 ms`, within `17.2–18.5 ms` host spread across 1M inner iterations): `candidate` uses the proved loop-scratch reuse path (`192 KiB` RSS, `3` syscalls, `21.8 KB` ELF — `7.0×` smaller than `previous`) and beats `--jit-native` (`45.77/46.28 ms`, `4.67 MB`) by `1.8×` / `23.8×` RSS.
- `inventory` (`previous warm/cold_ns`: `920/997 -> 955/1176 µs`, within `344–491 µs` spread): byte-identical `9,177 B` ELF to `previous`.

## Gate 6 — Compile speed profile & Safe/Fast ELF byte-identity

Measured on CPU 3 (`../table-fallback-v1-trial-runs/gate6_profile.mah`, run `gate6.ZuXy3Qz7/`, alternating Safe/Fast pairs per fixture). All 18 public + unrelated workloads plus all 5 compiling Gate 6 fixtures (**23/23**) emitted **byte-identical ELFs** between Safe (`6ab6173b…`) and ReleaseFast (`d2774fb6…`). All 4 refusal fixtures exited nonzero cleanly with **zero published output**.

| Fixture | Refusal | Safe median µs (spread) | Safe peak KiB | Fast median µs (spread) | Fast peak KiB | Prev median µs (KiB) | ELF bytes | Safe == Fast |
|---|---|---:|---:|---:|---:|---:|---:|---|
| `growing_replaced` | no | 742 (128) | 3,472 | 524 (189) | 2,608 | 761 (3,520) | 27,364 | yes |
| `mixed_key_kinds` | no | 683 (83) | 3,472 | 507 (267) | 2,608 | 760 (3,520) | 25,911 | yes |
| `lists_of_lists` | no | 685 (151) | 3,472 | 520 (67) | 2,608 | 726 (3,520) | 24,316 | yes |
| `short_lived_values` | no | 703 (83) | 3,472 | 512 (89) | 2,608 | 740 (3,520) | 27,816 | yes |
| `large_table_graph` | no | 1,273 (80) | 4,240 | 1,034 (105) | 3,376 | 1,651 (5,824) | 60,650 | yes |
| `refuse_cycle` | yes | 463 (202) | 3,024 | 272 (122) | 2,416 | 662 (2,940) | 0 | n/a |
| `refuse_metatable` | yes | 486 (222) | 3,024 | 250 (112) | 2,100 | 502 (2,748) | 0 | n/a |
| `refuse_rawget` | yes | 457 (211) | 3,024 | 243 (30) | 2,292 | 473 (2,748) | 0 | n/a |
| `refuse_coroutine` | yes | 437 (136) | 3,024 | 261 (118) | 2,416 | 491 (2,748) | 0 | n/a |

## Potential JIT transfer notes (no live JIT edits)

- **18 B/slot SwissTable hash part + 9 B/entry split dense array (`src/table.zig`):** Separating `u8 ctrl[cap+16]` + `u8 ktag`/`vtag` + `u64 kbits`/`vbits` cuts hash-table cache footprint vs `32 B` boxed nodes and enables 16-wide `AVX2` `vpmovmskb` probing (`2.5×–3.7×` faster on `tbl_sparse_hash`, `tbl_mixed_keys`, `tbl_delete_churn`, `mixed_key_kinds`, with `3×–7×` lower RSS).
- **Inline 6-slot micro-table & loop/helper reset-in-place:** Small short-lived dynamic tables (including identity-compared non-escaping probes) avoid heap allocation completely when capped at 6 slots and reset in place (`192 KiB` RSS, `3` syscalls, `1.8×–4.4×` faster than JIT on `tbl_identity_scratch` and `tbl_loop_scratch`).
- **Branchless Lua floor `%`/`//` with hoisted reciprocal/pow2 mask + read-before-write tag elision:** Eliminating hardware `idiv` and sign-branch mispredictions plus avoiding dirty tag-cacheline writes on steady-type dense overwrites delivers `2.0×–3.0×` over `--jit-native` on `tbl_hybrid_dense_sparse`.
- **Bump-slab `TableArena` + uniquely-owned child overwrite drop:** Grouping `64 B` headers in monotonic slabs and immediately dropping evicted uniquely-owned children cuts `lists_of_lists` to `11.9×` vs JIT (`82` vs `1,376` syscalls) and `tbl_parent_overwrite` to `7.5×` vs JIT (`576 KiB` vs `5,970 KiB` RSS).
