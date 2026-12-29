# Record shape — Gate 4, not compiler admission

## General limits and fixed caller

A valid implementation of `record_retained` must preserve exact 64-bit
two's-complement arithmetic for `id`, `weight`, and optional `bonus`, exact
left-to-right IEEE-754 binary64 summation for `sum_scale`, exact distinction
between absent `bonus` and present `0`, exact validation order before touching
`*out`, and complete release of every mapping before returning `RECORD_OK`.

Under generic unboxed storage of five fields (`id: i64`, `weight: i64`,
`bonus: i64`, `scale: f64`, `active + bonus_present` control), storing all four
64-bit fields plus at least 2 control bits requires `>= 32.25 B/rec` (or
`33 B/rec` with 1-byte control). At fixed Linux 4096 B base pages, `n = 262144`
generic unboxed rows span at least `2112` base pages (`8.25 MiB` at `33 B/rec`,
`2064` pages / `8.06 MiB` at `32.25 B/rec`), vs JIT's `154.3 MB` Peak RSS
(`577.6 B/rec` marginal over `retained=0`). With no external writable storage
and a 64 KiB stack limit (`<= 48 KiB` usable frame buffer), `n = 0` and
`record_churn` require **0 memory syscalls** (`3` process calls total:
`execve`/`ioctl`/`write`); small retained `n` that fits in stack scratch also
needs **0 memory syscalls**, whereas every non-zero large anchor
(`n >= 29127`) exceeds 64 KiB even under aggressive 3 B/rec compression,
imposing a universal floor of **>= 2 memory syscalls** (`mmap` + `munmap`,
`>= 5` process calls total) per large retained session.

For `record_churn`, every iteration depends serially on `prev` (`u = i ^ prev`),
so throughput is latency-bound by the `prev` recurrence chain rather than
memory bandwidth. Materializing a short-lived record in memory instead of
keeping fields in registers adds store-forwarding latency directly onto or
alongside that recurrence.

The fixed benchmark contract also admits problem-specific algebraic compression
(bounded 4-pass integer ranges allow 8 B/rec bit-packing for `n <= 4M`,
periodic `scale` allows 0 B/rec derivation, active-only selective storage
reaches `~3.19 B/rec`, and `record_churn`'s fixed constants admit 8 KiB LUTs).
Those establish the **task-specific ceiling** (`416 µs` / `2.06 MiB` or
`1.30 ms` / `768 KiB` on `retained=262144`, `1.35 ms` on `churn=524288`), but
are **NOT** general language compiler rules (Rule Z-6). The gap between generic
unboxed storage (`1.31–1.94 ms` / `8.25 MiB` vs JIT `185.8 ms` / `154.3 MB`)
and task-specific bit-packing (`0.42 ms` / `2.01 MiB`) is separated explicitly
below.

## Finite exact bounds search

[search.zig](../../../bounds/record-shape-v1/search.zig) (`zig test` passing,
all 3 tests) exhausts three finite grammars:

1. **Grammar 1 — Generic unboxed field layouts (`Bell(5) = 52` partitions × 3
   control encodings × 2 scale materializations):**
   - With `stored_f64` scale and 1-byte packed `ctrl`, the exact Pareto
     frontier on `(footprint B/rec, random B2 gather lines)` has two points:
     - **Hot/cold hybrid (`ctrl[1]`, `scale[8]`, `{id,weight,bonus}[24]`):**
       **`33 B/rec`**, `2` B2 gather lines, `25 B/rec` B2 hot footprint,
       `1 B/rec` selective B1 scan (matches `own/entry.S`).
     - **Full AoS (`{id,weight,bonus,scale,ctrl+pad}`):** **`40 B/rec`**,
       `1` B2 gather line, `40 B/rec` B2 hot footprint (`aos40` control).
   - Pure SoA (`ctrl[1]`, `scale[8]`, `id[8]`, `weight[8]`, `bonus[8]`,
     `soa33` control) matches `33 B/rec` footprint but incurs **`4` B2 gather
     lines** (strictly Pareto-dominated by hot/cold hybrid on gather lines).
   - Relaxing control to a 2-bit bitset reaches **`32.25 B/rec`** (at the cost
     of bit-addressing instructions); deriving `scale` drops stored footprint to
     **`25 B/rec`** (task-specific, not general).
2. **Grammar 2 — 64-bit packed row bit-budget (`n_max` under exact 4-pass
   worst-case recurrence induction):**
   - Proves `max_weight = 483` (`9` bits exact across 4 passes).
   - Exhausting all `(id_bits, bonus_bits)` splits proves the unique optimal
     53-bit split (storing `active` + `present`) is **`(27, 26)`** (`n_max >=
     4,190,000`, vs Claude's conservative `PACK_MAX = 4,000,000`), and the
     unique optimal 54-bit split (omitting `active`) is **`(27, 27)`** (`n_max
     >= 8,380,000`).
3. **Grammar 3 — Stack fast-path syscall frontier (`48 KiB` usable stack inside
   the `64 KiB` limit):**
   - At `33 B/rec` generic unboxed, stack scratch covers `n <= 1024` (`33,792 B`,
     `0` memory syscalls) — materialized as witness **`stack1024`**.
   - At `8 B/rec` packed, stack scratch covers `n <= 6144` (`49,152 B`, `0`
     memory syscalls; Codex R2 uses `6144`, Claude R2/synthesis use `5120`).
   - Across all 9 non-zero large retained anchors (`29127..262144`), the
     universal minimum is `>= 2` memory syscalls each (`18` total).

## Controlled swaps

[swap.mah](../../../bounds/record-shape-v1/swap.mah) materializes 8 isolated
controls from pinned `entry.S` (`f45f3a96...`) and pinned `synthesis.txt`
(`8f901fb0...`). Every control passed manual audit, 44/44 parity, and 0 warm/cold
JIT losses on CPU 3 (5×13 callable + 3 warm/cold process + 16-pair AB/BA):

| Control | Base | Change isolated | Key paired AB/BA effect (`new - old`) | Peak RSS / syscalls |
|---|---|---|---|---|
| `stack1024` | `own` (`33 B/rec`) | Raise stack cutoff `512 → 1024` (Grammar 3 witness) | `retained=1024`: **`-4,723.5 ns`** (`8.58 → 3.93 µs`, 16/16 faster) | `retained=1024`: `5 → 3` calls; `192 KiB` |
| `nostack` | `own` (`33 B/rec`) | Disable stack fast path (`n >= 1` uses `mmap`) | `retained=1`: **`+1,633 ns`** (`110 → 1,703 ns`, **15.8× slower**, 0/16) | `retained=1`: `3 → 5` calls |
| `prefault` | `own` (`33 B/rec`) | Add `MADV_HUGEPAGE` (`>=2 MiB`) + `MADV_POPULATE_WRITE` | `retained=262144`: **`-640.2 µs`** (`1.94 → 1.31 ms`, 16/16); `full`: **`-687.6 µs`** (16/16) | Same `8,452 KiB` RSS; `5 → 7` calls |
| `churn_stack` | `own` (`churn`) | Materialize 40 B stack struct per iter vs register scalar replacement | `churn=524288`: **`+1,076.9 µs`** (`3.17 → 4.23 ms`, **+34% slower**, 0/16) | Same `192 KiB` RSS, `3` calls |
| `aos40` | `own` (generic C) | Single 40 B/rec AoS struct (`1` B2 gather line, cold `scale` inside) | `retained=262144`: **`+359.5 µs`** (0/16); `full`: **`+1,012.4 µs`** (0/16) | **`10,176 KiB`** (`+17%` RSS, `39.2 B/rec`) |
| `soa33` | `own` (generic C) | Pure 33 B/rec SoA (`4` B2 gather lines) | Beats `aos40` (`-178.2 µs` / `-254.0 µs`, 16/16), loses to `own` hybrid (`+193.6 µs` / **`+736.1 µs`**, 0/16) | `8,448 KiB` (`32.3 B/rec`), `5` calls |
| `nohint` | `synthesis` (`8 B/rec`) | Remove `HUGE_MIN` rounding + `MADV_HUGEPAGE`/`POPULATE_WRITE` | `retained=87381`: **`+51.2 µs`** (0/16); `116508`: **`+79.3 µs`** (0/16); `262144`: **`+189.7 µs`** (0/16) | RSS drops **`2,056 → 576 KiB`** at `87381` (`-72%`), **`2,060 → 768 KiB`** at `116508` (`-63%`), `2,060 → 1,920 KiB` at `262144`; `7 → 5` calls |
| `nosmall` | `synthesis` (`8 B/rec`) | Disable `run_tiny`, `run_stack_small`, `run_stack` | `retained=1`: **`+1,698 ns`** (**16.4× slower**, 0/16); `retained=1024`: **`+2,170 ns`** (**2.46× slower**, 0/16) | `retained=1,1024`: `3 → 6` calls |

Key causal findings from the swaps:
1. **Hot/cold hybrid (`own`, `33 B/rec`) strictly beats BOTH naive AoS (`aos40`,
   `+1.01 ms` / `+17%` RSS) and pure SoA (`soa33`, `+736 µs`)** on generic
   unboxed storage: separating cold `scale` removes `+17%` cache/RSS waste vs
   AoS, while keeping `{id, weight, bonus}` contiguous cuts random partner
   gather streams from 4 to 2 vs pure SoA.
2. **Register scalar replacement on short-lived records beats stack structs by
   `34%` (`-1.08 ms` on `churn=524288`)** even with zero heap allocation.
3. **Stack fast-path saves `1.6–4.7 µs` (`2.2×–16.4×`) and eliminates 2–3
   syscalls** for bounded non-escaping small arrays (`<= 32–48 KiB`).
4. **Never round `< 2 MiB` mappings up to a 2 MiB huge page:** `nohint` shows
   that `synthesis`'s `HUGE_MIN = 640 KiB` buys `51–79 µs` at the cost of
   **2.7×–3.6× Peak RSS inflation** (`576→2,056 KiB` at `n=87381`,
   `768→2,060 KiB` at `n=116508`). Conversely, on mappings that **already**
   span `>= 2 MiB`, `MADV_HUGEPAGE` + `MADV_POPULATE_WRITE` saves `190 µs` on
   `2 MiB` (`synthesis`) and **`640–688 µs` (`33%`) on `8.25 MiB` (`prefault`
   on `own`)** with zero RSS inflation.

## Head-to-head summary & remaining gap

| Entry | Category | `retained=1024` ns | `retained=32768` ns | `retained=262144` callable ns | `retained=262144` warm/cold µs | `retained=262144` Peak RSS (KiB) | Marginal B/rec | `retained-full=262144` callable ns | `churn=524288` callable ns (warm µs) | Calls (`262144`) | ELF B |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| JIT (`--jit-native`) | Baseline VM | – | – | – | 185,819 / 187,325 | 150,676 | 577.6 | – (243,664 warm µs) | – (105,916 warm µs) | – | – |
| `aos40` (control) | Generic unboxed AoS (40 B) | 3,026 | 245,550 | 2,314,705 | 2,943 / 4,613 | 10,176 | 39.0 | 3,715,399 | 3,008,706 (3,068) | 5 | 18,736 |
| `soa33` (control) | Generic unboxed SoA (33 B) | 3,617 | 227,346 | 2,141,261 | 2,150 / 2,246 | 8,448 | 32.3 | 3,415,708 | 2,988,127 (3,046) | 5 | 23,056 |
| `own` (`entry.S`) | Generic unboxed hybrid (33 B) | 8,566 | 234,759 | 1,940,154 | 2,026 / 2,206 | 8,448 | 32.3 | 2,668,958 | 3,167,743 (3,241) | 5 | 17,264 |
| `stack1024` (witness) | `own` + Grammar 3 stack cutoff | 3,928 | 231,524 | 1,954,792 | 1,998 / 2,122 | 8,448 | 32.3 | 2,665,883 | 3,167,914 (3,246) | 5 | 17,264 |
| `prefault` (control) | `own` + `>=2 MiB` advice | 7,945 | 202,389 | 1,308,932 | 1,394 / 1,452 | 8,452 | 32.3 | 1,990,488 | 3,158,675 (3,247) | 7 | 17,328 |
| `codex-r1` | Task-packed 8 B + stride | 4,669 | 177,823 | 1,531,959 | 1,598 / 1,677 | 1,920 | 6.8 | 2,684,768 | 3,330,367 (3,420) | 5 | 22,184 |
| `agy-r1` | Task-packed 8 B / 3.19 B sel | 4,368 | 151,263 | 1,297,981 | 1,393 / 1,492 | **768** | **2.3** | 2,413,610 | 2,214,438 (2,273) | 5 | 28,344 |
| `claude-r1` | Task-packed 8 B + AVX2 | 3,026 | 91,001 | 637,945 | 700 / 724 | 2,060 | 7.3 | 826,788 | 1,940,705 (2,029) | 7 | 27,280 |
| `codex-r2` | Task-packed 8 B + AVX2 + 6K stk | 2,975 | 114,544 | 987,770 | 1,058 / 1,098 | 1,920 | 6.8 | 1,789,661 | 1,957,867 (2,024) | 5 | 29,096 |
| `claude-r2` | Task-packed 8 B + LUT churn | 1,503 | 63,569 | 420,177 | 474 / 505 | 2,060 | 7.3 | 667,841 | 1,377,790 (1,443) | 7 | 34,736 |
| `synthesis` | Task-packed 8 B + binade + LUT | **1,483** | **63,489** | **416,019** | **470 / 516** | 2,060 | 7.3 | **649,226** | **1,351,211 (1,422)** | 7 | 38,848 |

Notes: Marginal B/rec = `(peak_bytes(262144) - peak_bytes(0)) / 262144` (`peak_bytes(0) = 196,608 B` for all native binaries; `2,867,200 B` for JIT). `agy-r2` timed out at 12 min (`no completed answer`) and is preserved as failed with zero retries.

**Remaining gap breakdown:**
- Generic unboxed hot/cold (`own` / `prefault`) already delivers **`91.7×–133.3×`
  warm speedup and `17.8×` lower Peak RSS vs JIT** on `retained=262144` and
  **`32.7×` speedup vs JIT** on `churn=524288`, using 100% general
  value-preserving layouts.
- The remaining `~3.1×` CPU / `~4.1×` RAM gap between `prefault` (`1.31 ms`,
  `8.25 MiB`) and `synthesis` (`0.42 ms`, `2.01 MiB`) comes from contract-specific
  range bit-packing (`33 → 8 B/rec`), 0 B/rec periodic scale derivation, and
  8 KiB churn LUTs — none of which is transferred blindly to the general
  compiler.

## Transfer hypotheses only (proposed Phase 2A compiler rules for Gate 5A)

These are **hypotheses for Gate 5A**, NOT admitted compiler rules (no compiler
source, ledger entry, private validation, or Gate 6 measurement exists yet):

1. **Closed-shape record proof & layout (`record_shape`):**
   - Admit a table literal `{ k1 = v1, k2 = v2, ... }` (and arrays of uniform
     closed-shape records) only when whole-program analysis proves: fixed known
     string keys, no dynamic indexing (`t[expr]`), no metatable attachment, no
     unobserved-order `pairs()`/`next()`, no key addition/removal outside
     certified optional fields, and non-escaping object identity (`rawequal` /
     table-as-key / escaping closure/return).
   - **Layout rule:** Store unboxed fixed fields using **hot/cold splitting**
     when random/gather loops touch a strict subset of fields (cold fields in
     separate sibling arrays; co-accessed hot scalar fields in a compact
     contiguous AoS core; boolean flags & optional-field presence bits packed
     into a 1-byte/row `ctrl[]` side array). When all fields are co-accessed
     uniformly in sequential passes (e.g. `retained_records`'s 3-field
     `{sequence, weight, balance}`), contiguous unboxed AoS (`24 B/rec`, 0
     header/tag overhead) is optimal and avoids extra base pointers.
2. **Optional fields (`T | nil`) without NaN-boxing inflation:**
   - Represent optional closed-shape fields with a packed presence bit in
     `ctrl[]` (`1 B/rec` covers up to 8 booleans/optional fields) plus an
     unboxed payload slot (zeroed or gated by presence bit on read). Preserves
     exact `nil` vs `0` semantics without inflating every record field to
     16-byte tagged `Value`s.
3. **Short-lived non-escaping records (escape & lifetime):**
   - When a closed-shape record (including one returned from an inlined pure
     local helper like `contribution(i)`) does not escape its loop iteration,
     **scalar-replace its fields directly in registers** — never allocate a
     heap table and never materialize a stack struct unless address-taking
     requires it (`churn_stack` proves `+34%` penalty for stack structs).
4. **Retained closed-shape record arrays (storage & memory advice):**
   - Apply Phase 1 `dense_alloc` / `dense_loop` overflow-checked sizing before
     allocation; `n == 0` skips allocation (0 memory syscalls).
   - For proven non-escaping bounded-size arrays fitting `<= 32 KiB` (safely
     inside the 64 KiB stack budget), use a stack scratch buffer (0 memory
     syscalls; `stack1024`/`nosmall` prove `2.2×–16.4×` small-`n` win).
   - Above the stack threshold, use a single anonymous private `mmap` sized to
     the exact page-rounded footprint (packing sibling `ctrl`/`cold`/`core`
     arrays into one mapping) and `munmap` on all exits.
   - Apply `MADV_HUGEPAGE` + `MADV_POPULATE_WRITE` **only** when the natural
     mapping is ALREADY `>= 2 MiB` (never round `< 2 MiB` allocations up to
     2 MiB, avoiding `nohint`'s `2.7×–3.6×` RSS inflation while capturing
     `prefault`'s `-33%` speed win on `>= 2 MiB` retained arrays).
5. **Nested closed-shape records & explicit refusal boundary:**
   - Nested closed-shape sub-records with static non-aliasing lifetime flatten
     into the parent's field set (same hot/cold & scalar-replacement rules).
   - Any table violating closed-shape, non-escape, uniform element shape, or
     known-key proofs **refuses cleanly** with `op + line` (no silent fallback
     to untrialed generic hash-table codegen, per doc 93 & Rule Z-0).

## Replay

- Exact bounds search: `ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local zig test aot/bounds/record-shape-v1/search.zig`
- Controlled swaps: `./zig-out/bin/mahina aot/bounds/record-shape-v1/swap.mah <mode> <out>` for `<mode>` in `stack1024`, `nostack`, `prefault`, `churn_stack`, `aos40`, `soa33` (`.S`/`.c`), `nohint`, `nosmall` (`.c`). Pinned input SHA-256s are checked before materialization.
- Private archive `../record-shape-v1-trial-runs/` retains all raw prompts, answers, transcripts, `entry.c`/`entry.S`, `object.s`, `sections`, `score-1..5.json`, `native.tsv`, `summary.tsv`, and paired `.json`/`.tsv` files against shared seed `378254933` (`local.jnaF6Ee2`). Zero provider retries; seven paid requests consumed in total (3 Gate 2, 3 Gate 3, 1 Gate 4 synthesis).
