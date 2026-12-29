# Record shape v1 — Sealed Phase 2A Gate 5A + Gate 6 record

Base `1335f071` (`experiment/aot`, post-Phase 1 seal `1c6c19c0`). Frozen Gate 5A
Freeze #2 candidate bundle at `/home/bart/Projects/record-shape-v1-trial-runs/gate5-candidate/`
(Freeze #1 archived & verified at `/home/bart/Projects/record-shape-v1-trial-runs/rejected-1/gate5-candidate/`):

- Primary Safe `aot-compile`: `01477862a19b29a7cba8bd589cfd4ea9d7d5aa6b70cbb08edc210b2e4a0ceefe`
- Peer ReleaseFast `aot-compile-peer`: `f91292531ad2afb4291dfde8655a62aebf856c8ac31b36f1e8f1eb5c0f426383`
- `candidate.tsv`: `2ed4b8040a8f5e74c9a28052ca7dceb3aa188f0afda0955c0a8ef23bafcd4d3c`
- Inventory admitted into `aot/trials/ledger.tsv`: **273 declarations** (`272` added under
  `aot/whole/record_shape*.zig`, `1` narrow dispatch hook `fn.compile.compile`; `0`
  removed; `1774` unchanged; all `93` legacy operations/leaves remain `untrialed`).
- **Gate 5A unseen private holdout (`private.tsv`, externally attested at
  `aot-open-corpus` commit `cc69eb649a6282a2b2bce5a659dcbe0e2670e507`,
  `private.sha256` `a3e1cf9c9641162cf51023c0934b2fd856616afded211517a24818079e49e71e`):**
  **49/49 checks PASS** (39/39 boundary/error checks PASS, 10/10 timed workloads PASS,
  **0 `JIT PROCESS FAILURE`s**), beating `--jit-native` by **`1.26×–14.72×` warm** and
  **`1.31×–14.74×` cold**, cutting Peak RSS by **`15.9×–36.8×`**, and reducing syscalls
  to **`3–9`** (vs JIT `63–2,701`). Only 2 non-blocking `previous` `compile_ns` deltas
  (`priv_20457742098c`: `+24 µs` compile time while `1.23×` faster warm & smaller ELF;
  `priv_b9930cb411d7`: `+30 µs` compile time while `1.20×` faster warm & smaller ELF),
  both recorded in `seal.tsv`.
- **Freeze #2 general fixes over Freeze #1 (45/49 -> 49/49):** multi-return helper `.ret`
  copies all `0..plan.wanted` return slots with variable-arity nil-padding, and mixed
  multi-container init + parameterized config-record helper support via `for_prep` loop
  owner fix (`record_shape_cfg.zig`), `FieldSpec` SSA origin + lower-bound propagation,
  `refineEdge` integer compare narrowing, `mustWriteBeforeBack` multi-branch fill proof,
  `fillPrecedesUse` cross-function dominance, `dominatedByPeerNonNil` + generalized
  positive/negative-step `isProvenInBounds`, and merged-phi record stores.

## General Phase 2A compiler transfer rules

Implemented in isolated modules under `aot/whole/record_shape*.zig` (preserving all
sealed Phase 1 modules untouched, with two narrow dispatch lines in
`aot/whole/compile.zig`):

1. **Whole-program closed-shape proof & field constant propagation
   (`record_shape_cfg.zig`, `record_shape_proof.zig`):**
   - Decode production bytecode into pruned register SSA over reachable blocks with
     bounded work/clone budgets.
   - Admit fixed-key `{k1 = v1, ...}` table literals, single/nested state structs,
     and uniform arrays of closed-shape records only when whole-program proofs
     establish: static string-literal field keys only, no dynamic/computed keys
     (`t[k]`), no metatable ops, no `pairs`/`ipairs`/`next`, no observable object
     identity (`t1 == t2`, `print(t)`, `tostring(t)`), no mutating upvalue
     captures, no recursion, no post-store escape of array-stored records, and no
     escaping in-loop array phis.
   - Unify record shapes across ping-pong swaps and helper parameters via union-find;
     track per-field unconditional initialization (`init_pc` + `read_uninit`) and
     exact integer constant lattice (`FieldSpec.exact_state`) so immutable config
     record fields (`cfg = {lo = 1, hi = n, step = 1}`, `cfg.mod`) propagate exact
     bounds and constant divisors without special cases.
   - Refuse cleanly (`return null`) for any out-of-domain construct; do not route
     unproven record shapes into specialized emission.

2. **Layout selection (`record_shape_layout.zig` — directly from Gate 4 swaps &
   `search.zig`):**
   - **Contiguous unboxed AoS** when post-init loops touch all fields uniformly
     (e.g., `retained_records.lua` `{sequence, weight, balance}` -> `24 B/rec`, zero
     headers, zero hash buckets, zero value tags).
   - **Hot/cold split** (`ctrl[]` packed flags + separated cold fields + contiguous
     hot-tuple AoS, packed inside one allocation) when pre-sized arrays have
     selective/random loops or `bool`/optional fields (e.g., `record_hot_cold` ->
     `33 B/rec`, `32.6 B/rec` marginal RSS).
   - **Flat AoS** for dynamically grown arrays (`mremap`-safe).
   - **Zero** benchmark-specific bit-packing, range compression, or constant LUTs
     (Rule Z-6).

3. **Mixed field types (`i64`, `f64`, `bool`) & optional (`T | nil`) presence
   (`record_shape_layout.zig`, `record_shape_emit.zig`, `record_shape_arith.zig`):**
   - Support `i64` (exact two's-complement wrap and `mininteger`), strict IEEE
     `binary64` (`-0.0`, `NaN`, `±Inf`, subnormals, no FP reassociation), `bool`,
     and optional/cleared `T | nil` fields via packed presence/tag bits in `ctrl[]`
     plus unboxed payload slots.
   - Distinguish `false` vs `nil` vs `0` vs `true` in truthiness, `or` defaults, and
     `== nil` / `~= nil`.
   - Use exact Granlund-Montgomery nonnegative constant-divisor reciprocals
     (`computeMagic(d)`) for `//` and `%` (zero `idiv` in hot loops), inline SSE2
     for strict `binary64`, and sealed `cli_arith_ops.Bodies` fallback with explicit
     `tag == 3` boolean guards.
   - Deduplicated cold fault table (`record_shape_fault.zig`) preserves exact VM
     runtime diagnostics (`mahina: runtime error: ... at <path>:<line>`, flushed
     stdout, exit 1) for nil indexing (with `bc_names.originOf` local/field names),
     nil/bool arithmetic, nil ordered comparison, zero division/modulo, OOM, and
     invalid UTF-8 `arg[k]` (canonical 56-byte stderr before stdout).

4. **Non-escaping short-lived record scalar replacement & pure/mutating helpers:**
   - Non-escaping short-lived records (inline in loops or created/returned/mutated by
     inlined non-recursive local helpers such as `contribution(i)` in `churn.lua`)
     are scalar-replaced directly into frame/register slots with **zero heap
     allocation and zero memory syscalls**.
   - `compilePureRecords` runs ahead of `dense_loop.zig` only when `has_records` and
     zero `prim_array` sites exist, ensuring pure record churn workloads get inline
     record scalar replacement + constant-divisor strength reduction without altering
     any Phase 1 dense-array path.

5. **Retained record arrays & Linux OS-shim memory policy (`record_shape_alloc.zig`):**
   - Confine Linux memory syscalls (`mmap(9)`, `munmap(11)`, `mremap(25)`,
     `madvise(28)`) to `record_shape_alloc.zig`.
   - Overflow-checked byte sizing before allocation (`n <= 0` -> 0 memory syscalls).
   - Bounded stack scratch (`<= 32 KiB`) for proven non-escaping small arrays
     (`retained_records_small`: `192 KiB` RSS, `3` syscalls).
   - Single anonymous private `mmap` sized to exact page-rounded footprint above
     `32 KiB`, unmapped via `munmap` on all exits; geometric ×2 `mremap` with exact
     retry for dynamic append; clean OOM exit 1 on huge requests under 1 GiB
     `RLIMIT_AS`.
   - Apply `MADV_HUGEPAGE` + `MADV_POPULATE_WRITE` **only** when natural mapping
     size is already `>= 2 MiB` (never round `< 2 MiB` up to `2 MiB`).

6. **Shallow nested records & aliased sub-references:**
   - Flatten fixed-shape nested records (`{pos = {x=..., y=...}, w=...}`) into parent
     fields and alias local sub-references (`local p = pts[i].pos; p.x = ...`)
     directly to the flattened storage with bidirectional type/constant propagation.

## Gate 5A public & unrelated whole-program results (CPU 3, 9 reps warm/cold/compile)

Scored via `../record-shape-v1-trial-runs/score_record_shape.mah` (run
`score5.YX9O6sBb/`, validated by `aot/trials/score.mah`): **18/18 Safe == ReleaseFast
byte-identical ELFs**, **0 `JIT PROCESS FAILURE`s**, beating `--jit-native` on warm
and cold CPU across all 18 workloads (`2.1×–75.4×` warm, `3.3×–64.7×` cold) and
cutting Peak RSS by `18.5×–34.9×` on retained-record workloads.

| Workload | `n` | Cand warm / cold (ms) | JIT warm / cold (ms) | Warm / Cold vs JIT | Cand RSS (KiB) | JIT RSS (KiB) | Prev RSS (KiB) | ELF (B) | Syscalls |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `retained_records_small` | 1,024 | 0.057 / 0.073 | 0.600 / 1.645 | 10.5× / 22.5× | 192 | 4,814 | 4,416 | 10,432 | 3 |
| `retained_records_medium` | 32,768 | 0.290 / 0.320 | 4.788 / 5.799 | 16.5× / 18.1× | 768 | 18,350 | 141,212 | 10,433 | 5 |
| `retained_records_large` | 262,144 | 1.511 / 1.811 | 63.179 / 64.169 | 41.8× / 35.4× | 6,160 | 116,846 | 1,130,516 | 10,432 | 7 |
| `churn_small` | 4,096 | 0.062 / 0.079 | 0.881 / 1.760 | 14.2× / 22.3× | 192 | 4,392 | 192 | 9,174 | 3 |
| `churn_medium` | 65,536 | 0.290 / 0.307 | 6.416 / 7.225 | 22.1× / 23.5× | 192 | 4,392 | 192 | 9,175 | 3 |
| `churn_large` | 524,288 | 1.999 / 2.017 | 47.799 / 48.481 | 23.9× / 24.0× | 192 | 4,392 | 192 | 9,174 | 3 |
| `repro_retained_records` | 250,000 | 0.904 / 1.223 | 46.721 / 47.395 | 51.7× / 38.8× | 5,782 | 106,898 | 1,078,868 | 6,664 | 7 |
| `record_hot_cold` | 262,144 | 2.728 / 4.651 | 106.762 / 107.368 | 39.1× / 23.1× | 8,406 | 150,246 | 1,130,516 | 12,339 | 7 |
| `record_ping_pong` | 65,536 | 4.214 / 4.305 | 44.197 / 44.403 | 10.5× / 10.3× | 1,920 | 60,632 | 40,944 | 12,279 | 7 |
| `record_nested_array` | 262,144 | 1.790 / 2.078 | 134.966 / 134.477 | 75.4× / 64.7× | 6,160 | 215,134 | 147,728 | 10,837 | 7 |
| `record_multi_sidecar` | 262,144 | 3.963 / 4.640 | 140.650 / 139.450 | 35.5× / 30.1× | 10,260 | 233,778 | 180,498 | 11,421 | 15 |
| `record_helper_cfg` | 262,144 | 1.826 / 2.047 | 71.596 / 72.127 | 39.2× / 35.2× | 4,112 | 117,212 | 82,068 | 10,955 | 7 |
| `record_dynamic_append` | 262,144 | 1.333 / 1.559 | 50.148 / 51.286 | 37.6× / 32.9× | 4,108 | 86,346 | 65,552 | 10,411 | 19 |
| `record_multiret_churn` | 524,288 | 5.901 / 6.015 | 108.109 / 107.086 | 18.3× / 17.8× | 192 | 4,642 | 192 | 9,823 | 3 |
| `record_mixed_helper_oob` | 262,144 | 16.626 / 16.957 | 107.815 / 109.688 | 6.5× / 6.5× | 6,420 | 118,978 | 98,452 | 14,752 | 11 |
| `interest` (unrelated) | 10,000 | 0.064 / 0.098 | 0.414 / 1.261 | 6.5× / 12.9× | 192 | 4,096 | 192 | 143,704 | 4 |
| `random` (unrelated) | 10,000 | 0.057 / 0.089 | 0.398 / 1.250 | 7.0× / 14.0× | 192 | 4,026 | 192 | 143,552 | 4 |
| `inventory` (unrelated) | 400,000 | 0.807 / 0.867 | 1.705 / 2.860 | 2.1× / 3.3× | 3,072 | 5,590 | 3,072 | 9,175 | 6 |

Notes on non-blocking `previous` deltas (`score.mah` PASS):
- `record_multiret_churn` (`5.467 -> 5.901 ms` warm, `5.437 -> 6.015 ms` cold; spread
  `1.298 ms` / `1.452 ms`): `previous` routed this pure short-lived scalar churn loop
  through `dense_loop`'s register bank (`12,326 B` ELF), whereas `candidate` compiles
  it via `record_shape.compilePureRecords` stack slots (`9,823 B` ELF, `20%` smaller,
  `3` syscalls, `192 KiB` RSS, `18.3×` faster than `--jit-native`).
- `unrelated.tsv`: `interest` (`143,704 B`), `random` (`143,552 B`), and `inventory`
  (`9,175 B`) emit byte-identical ELFs to `previous`; the single-digit-microsecond
  deltas (`interest` warm `63 -> 64 µs`, `random` cold `84 -> 89 µs`) are measurement
  jitter on identical binaries.

Comparison against Phase 2 diagnostic assembly (`aot/diagnosis/assembly.md`):
- `retained_records_large` (`262,144`): compiler hits **`1.511 ms` / `6,160 KiB` (`24.0 B/rec`)**
  — matching handwritten `retained_records.s` (`1.512 ms` / `6,144 KiB`)!
- `churn_large` (`524,288`): compiler hits **`1.999 ms` / `192 KiB` (`0 B/rec`, 3 syscalls)**
  (vs handwritten register-resident `churn.s` `0.363 ms` — remaining ~5× gap is
  stack-slot register traffic inside the loop, a future general register-allocation
  upgrade in Phase 3, while already beating JIT by `23.9×` and `previous` by `12%`).

## Gate 6 — Compile speed profile & Safe/Fast ELF byte-identity

Measured on CPU 3 (`../record-shape-v1-trial-runs/gate6_profile.mah`, run
`gate6.w7NGGkS7/`, 12 alternating Safe/Fast pairs per fixture). All 18 public +
unrelated workloads plus the 4 compiling Gate 6 fixtures emitted **byte-identical
ELFs** between Safe (`01477862…`) and ReleaseFast (`f9129253…`). All 4 refusal
fixtures exited nonzero with `UnsupportedOperation` and **zero published output**.
No compile-speed blowup: `retained_records`, `churn`, and `repro_retained` compile
in `211–262 µs`, and a 12-field 128-statement record program compiles in `~1.2 ms`
and `~3 MiB` peak compile RSS.

| Fixture | Refusal | Safe median µs (spread) | Safe peak KiB | Fast median µs (spread) | Fast peak KiB | ELF bytes | Safe == Fast |
|---|---|---:|---:|---:|---:|---:|---|
| `retained_records` | no | 262 (148) | 2,056 | 253 (98) | 1,876 | 10,425 | yes |
| `churn` | no | 244 (72) | 2,056 | 235 (64) | 1,876 | 9,167 | yes |
| `repro_retained` | no | 219 (50) | 2,056 | 211 (35) | 1,876 | 6,655 | yes |
| `large_12field_128stmt` | no | 1,204 (120) | 3,208 | 1,172 (73) | 3,028 | 84,617 | yes |
| `refuse_metatable` | yes | 161 (24) | 2,056 | 158 (27) | 1,876 | 0 | n/a |
| `refuse_tostring` | yes | 168 (10) | 2,056 | 156 (15) | 1,876 | 0 | n/a |
| `refuse_rawequal` | yes | 166 (49) | 2,056 | 157 (22) | 1,876 | 0 | n/a |
| `refuse_pcall` | yes | 178 (27) | 2,056 | 167 (20) | 1,876 | 0 | n/a |

## Potential JIT transfer notes (no live JIT edits)

- **Closed-shape dense record arrays & hot/cold splitting:** The VM/JIT currently
  allocates one heap `Table` per retained record (`~440–580 B/rec` on
  `retained_records_large` and `record_hot_cold`, vs `24–33 B/rec` here). A future
  JIT/GC hidden-class table-array representation (unboxed AoS or hot/cold split
  when a dense array holds uniform single-shape tables with no escaped aliases)
  would eliminate >90% of heap traffic and GC mark/sweep overhead on retained
  record workloads.
- **Short-lived record allocation sinking (scalar replacement):** On `churn`,
  sinking non-escaping short-lived table literals across inlined helper boundaries
  eliminates 100% of allocations in the trace loop (recoverable on side exit via
  snapshot materialization).
- **Nonnegative constant-divisor reciprocal strength reduction:** In integer loops
  with proven nonnegative induction variables (`for i = 1, n`), replacing `% k` /
  `// k` with `mul + shr + imul + sub` removes `idiv` latency in trace codegen too.
