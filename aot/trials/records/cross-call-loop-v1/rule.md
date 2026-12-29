# Cross-call loop v1 — Phase 3 Gate 5A + Gate 6 Candidate Record (Freeze #5)

Base `46ff9317` (`experiment/aot`, post-Phase 2C seal `644bdd2e` + doc 93 `e02fd6e0` and Phase 3 Gate 4 `46ff9317`).

- **Status:** **CANDIDATE FREEZE #5 (HARD STOP BEFORE UNSEEN HOLDOUT SCORING, `seal.tsv`, `aot/trials/ledger.tsv`, AND COMMIT)**
- **Archived Freeze #1:** `/home/bart/Projects/cross-call-loop-v1-trial-runs/rejected-1/gate5-candidate/` (`75b1a9e6…` / `f4d51178…` / `40cd15fe…`, `SHA256SUMS` verified `OK`; scored 52/53 correctness on unseen private holdout, blocked by 1 traceback mismatch + 5/10 JIT timed losses + 3 regressions vs `previous`).
- **Archived Freeze #2:** `/home/bart/Projects/cross-call-loop-v1-trial-runs/rejected-2/gate5-candidate/` (`965dac2b…` / `b4fc5a0a…` / `824a1fbc…`, `SHA256SUMS` verified `OK`; scored 52/53 correctness on unseen private holdout, 6/10 timed passing including `simd_float_ieee` `13.0×` / `7.72×`, blocked by 1 small nested helper nil-field traceback check + 4 scalar-loop/flat-record JIT losses + 1 geometric array growth RSS regression).
- **Archived Freeze #3:** `/home/bart/Projects/cross-call-loop-v1-trial-runs/rejected-3/gate5-candidate/` (`2a027dae…` / `aa64eba4…` / `73127a32…`, `SHA256SUMS` verified `OK`; scored 52/53 correctness, 8/10 timed passing `1.32×–13.1×` vs JIT, `0` `tier0` RSS regressions, blocked by Check #32 small nested nil-record-field-index traceback + 2 `cross_call_hoist` timed workloads).
- **Archived Freeze #4:** `/home/bart/Projects/cross-call-loop-v1-trial-runs/rejected-4/gate5-candidate/` (`32a30154…` / `8c2b2684…` / `0c58ab78…`, `SHA256SUMS` verified `OK`; scored **53/53 correctness PASS** including 6/6 `error_traceback_exact`, 9/10 timed passing `1.76×–13.1×` vs JIT, `0` `tier0` regressions, blocked ONLY by 1 timed workload `cross_call_hoist` #2 at `85.34 ms` vs JIT `82.08 ms`).
- **Freeze #5 digests:**
  - Safe `aot-compile`: `96f0f2f0cabc7344f6763185f6725e32906a8c8b98f68b889daa663fbbbd4ea1` (16,850,952 B)
  - ReleaseFast `aot-compile-peer`: `5458e5758c133bbee5b59bb4db358d408638e955ec1c04c96e36c8b41599c866` (19,205,408 B)
  - `candidate.tsv`: `2d4284c2d66f84c97586e6ebbec033a50ca5ba5f6d5a0a17c96594e4c20c89a9` (3,428 lines = header + 3,427 rows, 316,349 B)
  - Freeze bundle: `/home/bart/Projects/cross-call-loop-v1-trial-runs/gate5-candidate/` (`SHA256SUMS` verified `OK`)
- **Inventory delta vs `aot/trials/ledger.tsv`:** `2,783 -> 3,427` declarations (`+644` new `cross_call_loop*` declarations, `1` modified `fn.compile.compile` narrow dispatch hook, `0` removed, `0` non-`cross_call_loop` added, `0` edits to sealed Phase 1 / Phase 2A / Phase 2B / Phase 2C or untrialed legacy declarations).
- **Zero drift on pinned examples:** all 9 `aot/whole/examples/*.mah` examples (`dirty`, `frames`, `interest`, `inventory`, `oscillator`, `random`, `seating`, `sensors`, `survey`) emit **byte-for-byte identical ELFs** (`Safe == Fast == Phase 2C sealed` `6ab6173b…`).

## Freeze #5 General Architectural Fixes (Rule Z-6 & Rule Z-7)

The single remaining Freeze #4 timed gap (`cross_call_hoist` #2 — written `boxed9` arrays falling back to `rt_uarr_get`/`rt_uarr_set` + `rt_sync_hoisted_arr` inside hot loops, stale inline caps, and `[rbp]` polymorphic arithmetic spill traffic) was resolved architecturally inside `aot/whole/cross_call_loop*.zig` (zero benchmark-specific code, zero edits to sealed Phase 1/2 modules, 100% deterministic lifetimes, ZERO tracing GC):

1. **Hoisted `boxed9` (`mode = 3`) dense-array fast paths & zero-call hot loops (`cross_call_loop_rt.zig`, `cross_call_loop_emit.zig`):**
   - Enabled `mode = 3` (`boxed9`, `!flag_owns_children`) in BOTH `emitActiveLoopEnter` AND `rt_sync_hoisted_arr`, so written `boxed9` dense arrays hoist `(data_ptr, len, mode)` across inner loops and inlined helpers.
   - Added straight-line `allSitesBoxed` + inline `mode == 3` `boxed9` overwrite fast path in `emitSetTableOp` (zero helper calls, zero header loads on in-bounds updates; `owns_children` dynamic-table arrays safely fall back to `rt_uarr_set`).
   - Moved ALL cold slow paths (`DeferredTableGet` -> `rt_uarr_get`, `DeferredTableSet` -> `rt_uarr_set` + `rt_sync_hoisted_arr`, `DeferredDivCache` -> `recip_store` / `fdiv_recip_scalar`) out-of-line to function-epilogue stubs via `RegLoc` / `captureRegLoc` / `captureDstRegLoc` (keeping `kind == 0` power-of-two `sar`/`and` inline), cutting hot-loop code footprint and eliminating inline `call` instructions completely (`0 calls` in hot loop).
2. **Hoisted array capacity, field-array writes, consistent inline caps & invariant `m_table` pinning (`cross_call_loop_plan.zig`, `cross_call_loop_emit.zig`):**
   - Raised `max_hoisted_arrs` `6 -> 8`, harmonized stale `96 -> 160` inline caps in `will_inline` / `max_hops`, added `top_field_slot` + callee `set_index` `c_field_slot` + `.move` tracking (`bb_field_arr`) so `c.a[k] = v` writes hoist through record-field arrays identically to reads, and added `pinned_tags` so hot invariant `m_table` locals pin into free `r13..r15` GPR slots (counting `.get_field`/`.set_field`/`.get_index`/`.set_index` in `use_count`).
3. **Polymorphic arithmetic & hoisted-access register forwarding + immutable const-`i64` upvalues (`cross_call_loop_effects.zig`, `cross_call_loop_emit.zig`):**
   - Fixed pre-existing `.set_upval` operand swap (`ins.b` = upval index, `ins.a` = value reg) at Pass 1 (with transitive parent-chain `upval_written` propagation) AND Pass 3 (`ef.writes_upvals`), verified against `sibling-multiret` in `aot/cost/test_source.mah`.
   - Added dominance-checked `upval_const_i64` propagation for immutable constant integer upvalues (folded directly into `bb_const_i64` on `.get_upval`), enabling constant `emitIntDivModConst` and immediate arithmetic across closures.
   - Added `load_rhs_first`, `.rax`/`.rdx` forwarding (`next_rax_reg` + `next_rdx_tag`), and `isConsumedImmediatelyFromRaxPoly` dead-spill elision to polymorphic `defer_float` `emitBinArith` + `DeferredFloatArith.skip_spill`, plus `val_in_rax` preloading on hoisted `.set_index`, `isConsumedImmediatelyFromRax` on hoisted `.get_index` & bitwise ops, and 0-byte `jmp` elision on inlined `.ret`.

## Freeze #4 General Architectural Fixes (Preserved)

Both remaining Freeze #3 blockers were resolved architecturally inside `aot/whole/cross_call_loop*.zig` (zero benchmark-specific code, zero edits to sealed Phase 1/2 modules, 100% deterministic lifetimes, ZERO tracing GC):

1. **Check #32 — Exact multi-frame tracebacks on all small nested nil-record-field-index paths (`cross_call_loop_cfg.zig`, `cross_call_loop_effects.zig`, `cross_call_loop.zig`):**
   - `Budget.mayBenefit()` accepts nested record/index helpers even in loop-free small scripts; Pass 3 marks `has_nested_index_fault` whenever a nested callee `pr.id > 0` indexes a target whose pre-instruction tag mask at that PC is not pure `m_table` (covering direct `nil` arg, omitted arg, conditional nil/table, table/array lookup returning nil, and nested record field nil), ensuring exact VM `stack traceback:` + `in function` emission instead of falling through to single-line sealed `record_shape`.
   - Fixed Pass 1 `.call` with `nres == bc.all_results` (`print(total, finish(ctx.st))`) to clear `cur_sites[base + ri]` before OR'ing callee return sites so return-register reuse never poisons record arguments as dynamic-index tables.
   - Moved `call_fm == 0` unknown-callee poisoning out of Pass 1 into the post-convergence pass so callback fields, closure tables, and forward-declared helpers resolve cleanly before any fallback poisoning.
2. **Flat closed-shape record union-schema & tag/const unification (`cross_call_loop_effects.zig`, `cross_call_loop_emit.zig`, `cross_call_loop_vec.zig`):**
   - Extended `reconcileFlatMask` to unify compatible pure-flat record sites whose sorted field union fits in `<= 64` fields AND merge per-field `tags` + `const_state` across every site in the equivalence class, plus `TableSite.init_block_end` / `uncond_init` tracking so conditionally initialized fields include `m_nil`.
   - Added single-source-of-truth `ProtoInfo.singleStaticTag(r)` (shared by BOTH `cross_call_loop_emit.zig` and `cross_call_loop_vec.zig`'s `FrameAccess.loadReg`) and `Program.flatFieldSingleTag(sites_m, str_id)` (shared by scalar field loads/stores and AVX2 loop-invariant field loads) for 100% sound dead tag-store/tag-load elision across all scalar and vectorized loops.
   - Added `Program.flatFieldConstI64(sites_m, str_id)` and straight-line `bb_const_i64` forwarding so immutable constant-`i64` flat record fields fold directly into `emitIntDivModConst` (with compact 7-byte `imul r64, r64, imm32` for signed 32-bit divisors) and `add`/`sub` `imm32`.
3. **Cross-call inlining, callee-saved register pinning, compact hot-loop codegen & `has_io` ABI safety (`cross_call_loop_effects.zig`, `cross_call_loop_plan.zig`, `cross_call_loop_rt.zig`, `cross_call_loop_emit.zig`):**
   - Reachable `ProtoInfo.exactRetCount()` (ignoring unreachable compiler-appended trailing `ret 0`) + per-return-position monomorphic summaries (`ret_pos_tags/sites/fns[8]`), eliminating dead implicit fallthrough nil-fills and unnecessary runtime return-count checks (`ret_count_min >= n_want`).
   - Raised hot-loop single-target inline budget (`<= 160` ops, `loop_inline_ops <= 512`, `can_inline_call <= 192` ops, `max_inline_regs = 64`), multi-target inline budget (`<= 4` targets at `<= 48` ops, `<= 8` at `<= 24` ops), and `max_hoisted_fields` (`8 -> 12`) across closed-set multi-target callees.
   - Added `FuncPin` (pinning up to 4 hot exact-typed params/locals in `rbx`, `r13`, `r14`, `r15` for loop-free non-IO out-of-line callees; `.rbx` only when `has_io`), `min_call_args` prologue elision, and `cli_print_rt` `r15` stdout-cursor preservation (never saving/restoring `r13..r15` in `has_io` callees).
   - Enabled 64 sequential collision-free `G2b` runtime divisor cache slots (zeroed once at `main` entry) in BOTH inlined helpers and out-of-line callees (`pi.id > 0`), with compact zero-taken-branch `kind == 2` hot fallthrough + shared `fdiv_recip_scalar` fallback for kinds 1/3.
   - Moved float arithmetic and type/bitwise faults in `emitBinaryArith` / `emitBitwise` to out-of-line cold epilogue stubs (`DeferredFloatArith`, `deferBitTypeFault`, `deferTypeFault`), skipping unreachable non-number fault paths when operands are statically `m_i64 | m_f64`; added `isConsumedImmediatelyFromRax` and `bb_copy` dead-temp elision; fixed all 6 signed 32-bit immediate sites to use `movRegImm32` (`u32`) / `movRegImm32Sx` (`i32`).

## Admitted General Compiler Rules (`decision.md` G1–G6 — Strict Rule Z-6)

Implemented in 10 isolated modular files under `aot/whole/cross_call_loop*.zig` (`cross_call_loop.zig`, `_cfg.zig`, `_effects.zig`, `_plan.zig`, `_avx2.zig`, `_vec.zig`, `_emit.zig`, `_fault.zig`, `_rt.zig`, `_test.zig`), routed via a narrow dispatch hook in `aot/whole/compile.zig`:

1. **G1 — Alias-guarded 4-wide AVX2 integer loops:** runtime alias & forward-overlap check (`dst != src`, no `[dst, dst+len)` / `[src, src+len)` overlap) with exact scalar fallback; stencil/offset-index unaligned `vmovdqu` loads; narrow `i32` (`vpmuldq`) vs wide `i64` (`3x vpmuludq`); exact wrapping reductions and scalar tails.
2. **G2a / G2b — Exact Lua signed 64-bit floor-div/mod (`//`, `%`, incl. `INT64_MIN // -1`):** 4-wide AVX2 hoisted reciprocal multiplication for loop-invariant non-zero divisors + hoisted scalar `mulq` reciprocal + 1-entry stateful runtime divisor cache (`(cached_d, magic, shift)`) across loops, inlined helpers, and out-of-line callees + exact zero-divisor fault.
3. **G3 — Strict IEEE-754 non-FMA AVX2 `f64` vectorization:** `vmulpd`/`vaddpd`/`vsubpd`/`vdivpd`/`vsqrtpd` and ordered quiet `vcmppd` + `vblendvpd` preserving `-0.0` sign bits and NaN payloads; zero FMA and zero FP reassociation; strictly left-to-right ordered `vaddsd` lane folds.
4. **G4 — Interprocedural effect/alias closure, selective inlining & cross-call hoisting:** Tarjan-SCC & flow-sensitive points-to/callee closure (`pc_tbl_sites`, `pc_call_fns`), pure & void-store helper inlining into AVX2 loops, zero-copy scalar call inlining with exact `InlineFrame` chain preservation, direct fixed-offset & union-schema closed-shape records (`<= 64` fields), single-tag & const-field elision, cross-call hoisting of read-only record fields and dense arrays (including `c.a[i]` record-field arrays), and callee-saved GPR/XMM pinning (`rbx`, `r13`, `r14`, `r15`).
5. **G5 — Guarded small-set branch dispatch (no eager all-arm `cmov`):** guarded conditional branch chain with exact `attempt to call a <type> value` fault on miss; `cmov` reserved strictly for cheap side-effect-free leaf min/max.
6. **G6 — Soundness, effect barriers, exact diagnostics & 100% deterministic lifetimes (ZERO tracing GC):** stack/scratch reuse (including `r12`-hosted scratch across non-recursive inlined calls), monotonic `TableArena` bump slabs + immediate `munmap` on geometric dense-array growth + deterministic direct-VMA cleanup (`rt_thp_destroy` + `arena_destroy` on every normal/OOM/fault exit), and compile-time refusal (`error.UnprovedTableLifetime`) on any cyclic table reference.

### Rejected Rule Z-6 Shortcuts (Excluded)
- No benchmark-specific algebraic rewrites, loop-body constant folding of specific recurrence shapes, or closed-form arithmetic shortcuts.
- No eager all-arm `cmov` evaluation of multi-arm dispatches (falsified in Gate 4 `swaps.tsv`).
- No FMA or FP reassociation on `f64` loops.
- No tracing GC or silent leak fallback for cyclic dynamic table graphs.

## CPU-3 Whole-Program Scoring (`score5.pEeDdytv`, 17/17 PASS, Safe == Fast 17/17, 0 JIT Losses)

- **Public Phase 3 suite (10/10 PASS, 0 refusals, 0 JIT losses, all compile `389–710 µs`):**
  - `ccl_simd_int_narrow` (`262144`): `0.722 ms` warm / `0.919 ms` cold vs JIT `4.602 / 5.693 ms` (**6.37× / 6.19×**), vs prev `4.166 / 4.452 ms` (**5.77× / 4.84×**, 2.3× less RSS, 4.1× fewer syscalls).
  - `ccl_simd_int_wide` (`262144`): `0.327 / 0.685 ms` vs JIT `5.476 / 6.553 ms` (**16.75× / 9.57×**), vs prev `3.613 / 3.842 ms` (**11.05× / 5.61×**, 2.3× less RSS, 4.1× fewer syscalls).
  - `ccl_simd_float_ieee` (`262144`): `0.895 / 1.210 ms` vs JIT `9.615 / 10.564 ms` (**10.74× / 8.73×**), vs prev `1.015 ms` warm (**1.13×**), `6.03 MiB` RSS vs JIT `18.87 MiB`, `12` syscalls.
  - `ccl_vec_divmod` (`262144,-7`): `0.697 / 0.791 ms` vs JIT `5.527 / 6.504 ms` (**7.93× / 8.22×**), vs prev `4.081 / 4.251 ms` (**5.86× / 5.37×**, 2.1× less RSS, 4.1× fewer syscalls).
  - `ccl_stateful_div_cache` (`262144,13`): `0.792 / 0.822 ms` vs JIT `2.131 / 3.268 ms` (**2.69× / 3.98×**), vs prev `1.558 / 1.573 ms` (**1.97× / 1.91×**), `6` syscalls.
  - `ccl_pure_inline_hoist` (`262144`): `0.271 / 0.341 ms` vs JIT `15.953 / 16.976 ms` (**58.87× / 49.78×**), vs prev `1.532 / 1.575 ms` (**5.65× / 4.62×**), `9` syscalls.
  - `ccl_cross_call_ool` (`262144`): `0.849 / 0.901 ms` vs JIT `2.382 / 3.538 ms` (**2.81× / 3.93×**), vs prev `2.171 / 2.194 ms` (**2.56× / 2.44×**), `6` syscalls.
  - `ccl_small_set_dispatch` (`262144`): `0.460 / 0.472 ms` vs JIT `4.647 / 5.779 ms` (**10.10× / 12.24×**), exact `9,302 B` ELF matching Phase 2B, `192 KiB` RSS vs JIT `4.50 MiB` (**24.0× smaller**), `3` syscalls.
  - `ccl_alias_guard_mixed` (`131072`): `0.377 / 0.441 ms` vs JIT `1.688 / 2.851 ms` (**4.48× / 6.46×**), `1.88 MiB` RSS vs JIT `5.64 MiB`, `7` syscalls vs prev `9`.
  - `ccl_composed_whole` (`65536`): `0.868 / 0.930 ms` vs JIT `10.221 / 11.590 ms` (**11.78× / 12.46×**), vs prev `0.898 / 0.915 ms` (**1.03×** warm), `1.50 MiB` RSS vs JIT `6.41 MiB`, `11` syscalls.
- **Unrelated regression suite (7/7 PASS, 0 JIT losses, 6/7 ELF byte-identical to `previous`):**
  - `interest`, `random`, `inventory`, `mixed_key_kinds`, `lists_of_lists`, `short_lived_values`: identical ELF sizes and hashes to `previous`.
  - `growing_replaced_tables` (`65536`): `1.443 / 1.618 ms` vs JIT `4.663 / 5.656 ms` (**3.23× / 3.50×**), vs prev `3.192 / 3.328 ms` (**2.21× / 2.06×**), `6.79 MiB` RSS vs JIT `8.89 MiB`, `18` syscalls.
- **Sustained Freeze #2, #3, #4, and #5 general pattern benchmarks (all CPU-3 verified on final Freeze #5 binary):**
  - `bench_f2_patterns.mah` (9/9 PASS, `0` fails, up to **8.03×** vs JIT), `bench_f3_patterns.mah` (7/7 PASS, `0` fails, up to **5.38×** vs JIT), `bench_f4_patterns.mah` (7/7 PARITY OK; 5/5 core `cross_call_hoist` cases **1.22×–5.09×** vs JIT).
  - `bench_f5_patterns.mah` (4/4 PASS, all beat BOTH `previous` AND `--jit-native`):
    - `f5_boxed_tonumber_inlined_3r2w`: **`14.15 ms`** (**1.62×** vs JIT `22.92 ms`, **1.52×** vs prev `21.44 ms`, **2.13×** faster than Freeze #4's `30.10 ms`; `objdump` hot loop: `279` insns, **`0 calls`**, `56 [rbp]`, `15 [r12]` vs Freeze #4's `430` insns, `9 calls`, `141 [rbp]`, `28 [r12]`).
    - `f5_ctx_field_arr_inlined_3r2w`: **`14.25 ms`** (**1.85×** vs JIT, **1.33×** vs prev; **`0 calls`**).
    - `f5_large_helper_110ops_3r2w`: **`52.74 ms`** (**1.68×** vs JIT, **1.31×** vs prev; **`0 calls`**).
    - `f5_boxed_records_arr_3r2w`: **`5.82 ms`** (**11.93×** vs JIT, **4.20×** vs prev).

## Gate 6 — Compiler Engineering, Scale Bounds & Adversarial Audit

- **Countable-proxy unit tests (`aot/whole/cross_call_loop_test.zig`):** pinned deterministic bounds on CFG construction, Tarjan-SCC effect closure, 24-branch nested CFG, 48-field flat closed-shape record, 3-way mutual recursion SCC, 16-table alias lattice, cyclic-table refusal, stencil vectorization, flow-sensitive `pc_call_fns` + flat-record survival, void leaf store helper vectorization, small nested nil-field traceback claiming, `exactRetCount()`, union-schema tag unification, `print(total, finish(ctx.st))`, `flatFieldConstI64`, per-return-position `(i64, f64, table)` summaries, AND Freeze #5 field-array set hoisting, 160-op inline cap, invariant table pinning, and const upvalue folding; all pass under `std.testing.allocator` leak checking (`zig build aot-test`: **178/178 PASS**).
- **Adversarial profiling audit (`/home/bart/Projects/cross-call-loop-v1-trial-runs/gate6_profile.mah`, `GATE6_AUDIT_OK`):**
  - `cfg_24branch_nested`: `644 µs`, `24,949 B`, 2× deterministic, Safe == Fast, exact VM parity (`out=8898`).
  - `record_24fields`: `451 µs`, `22,608 B`, 2× deterministic, Safe == Fast, exact VM parity (`out=16150 103 72`).
  - `record_48fields`: `454 µs`, `23,615 B`, 2× deterministic, Safe == Fast, exact VM parity (`out=41550 340`).
  - `mutual_scc_3way`: `399 µs`, `25,165 B`, 2× deterministic, Safe == Fast, exact VM parity (`out=177 21`).
  - `alias_16tables`: `414 µs`, `24,205 B`, 2× deterministic, Safe == Fast, exact VM parity (`out=6144 15 180`).
  - `cyclic_table_refusal`: `402 µs`, cleanly refused with exact source line (`:1: UnprovedTableLifetime (cyclic_table_lifetime)`).
- **Pre-existing bugs noted (Rule #0.5 — sealed Phase 2 modules untouched per strict invariant):**
  - Sealed Phase 2A `aot/whole/record_shape_layout.zig:207` (`hot_off += 8` on `u8`) overflows in ReleaseSafe on closed-shape records with `>16` fields (`hasPhase3Win` safely routes `17..64`-field closed-shape records through Phase 3).
  - Sealed Phase 2C `aot/whole/table_fallback_emit.zig` (`mul_kr` when `prev_rax_reg == rhs_r`) overwrites `rax` with `lhs_k` before reading `rhs_r` from `rax`, producing `lhs_k * lhs_k` (`2 * a[i] -> 4`). `cross_call_loop_emit.zig` clears `prev_rax_reg = null` before `mov rax, lhs_k` and is immune.

## Local Verification Gates (All Green on Final Freeze #5 Binary)

- `zig build aot-test`: **178/178 PASS** (zero leaks under `std.testing.allocator`).
- `aot/whole/test.mah` & `aot/cost/test_source.mah` (full whole-script suite including `test_calls`, `test_records`, `test_closures`, `test_tables`, `test_cross_call_loop` #1–#28 covering Freeze #5 `boxed9` hoisted writes, `c.a[k] = v`, `owns_children` dynamic-table safety, immutable const vs mutated upvalues, all Check #32 nested nil-record-field-index traceback variants, union-schema flat records, `has_io` callee stdout cursor, all 4 `G2b` divisor kinds, `--report-passes` / `--disable=*`, and all 9 examples): **PASS**.
- `zig build test`: **PASS**.
- `bench_f2_patterns.mah` (9/9 PASS), `bench_f3_patterns.mah` (7/7 PASS), `bench_f4_patterns.mah` (7/7 PARITY OK; 5/5 core `cross_call_hoist` `1.22×–5.09×` vs JIT), `bench_f5_patterns.mah` (4/4 PASS beating both `previous` `1.31×–4.20×` and JIT `1.62×–11.93×`): **PASS**.
- `score_cross_call_loop.mah` (`score5.pEeDdytv`): **17/17 PASS**, `SAFE_FAST_IDENTICAL 17/17`, **0 JIT losses**.
- `gate6_profile.mah`: **`GATE6_AUDIT_OK`**.
- `9/9 aot/whole/examples/*.mah`: **byte-identical** (`Safe == Fast == Phase 2C sealed`).
- Trial checker pin diff (`b04ba1ca`), `zig test aot/trials/inventory.zig` (PASS), `aot/trials/test.mah` (89/89 PASS): **PASS**.
- `zig fmt --check aot/whole`, `just fmt-check`: **PASS**.

## Freeze #6 General Optimizations (HOT #1 Disassembly Redundancy Elimination)

Archived Freeze #5 to `/home/bart/Projects/cross-call-loop-v1-trial-runs/rejected-5/gate5-candidate/` (`sha256sum -c SHA256SUMS` OK on `rejected-1..5` and `gate5-candidate`).

### General Rules Added (Strictly inside `aot/whole/cross_call_loop_{effects,plan,emit,test}.zig`, Rule Z-6)

1. **Preheader loop versioning + proved bounds + pinned `buf` GPRs (`analyzeLoopVersioning`, `emitForPrep`/`emitForLoop`):**
   - For `for_num` loops with hoisted dense arrays and no out-of-line calls/IO, proves preheader-checkable array mode (`i64`, `f64`, or non-aliasing read-only `boxed9`) and index bounds (`i + delta`, `(x % M) + 1`, `(x & K) + 1`, constant `C >= 1`) across both top-level loop ops and single-target inlined callees, with alias-safety closure disqualifying any hoisted array aliased by an unversioned write.
   - Emits a fast versioned loop body (zero per-access mode/bounds/kind guards, `buf` pointers pinned in free callee-saved `r13..r15` slots after excluding dead pre-inline arg-copy temps from GPR pinning) paired with a full-guard slow fallback loop when any preheader check fails (`len`, `mode`, `M <= 0`, non-int `M`, or OOB).
   - Entry-block dominating SSA preservation (`!has_backedge and !post_ctrl_written[r]`) preserves pre-branch index ranges, known tags, and constants across forward `if/else` joins inside inlined DAG callees.
2. **Safe-by-default basic-block dead tag-store elision (`isDefTagDeadInBB`, `storeRegTagImmCertain`, `storeRegImmCertain`):**
   - Single-outcome definitions whose stack tag slot is dead within the basic block (or superseded before any control-flow merge) elide `[rbp + off + 8]` tag stores while recording `bb_known_tag[dst]` for downstream `regTagsAt`/`loadReg`/`loadRegTag`/`captureRegLoc`. Sites with internal control-flow joins retain unconditional tag stores.
3. **Spine-dominator `imm_const_i64` constant propagation across `or`/init diamonds (`cross_call_loop_effects.zig`):**
   - Tracks each non-captured local's last mandatory-spine (`cpc >= max_fwd_target`, `pc_loop[cpc] < 0`, no backward jump spanning `dpc`) constant `i64` load so `local n = math.floor(tonumber(arg[1]) or N); local m = 256; local ctx = { m = m }` folds `ctx.m` into `flatFieldConstI64` and `emitIntDivModConst` (eliminating per-iteration cache-struct loads and dynamic mod sequences).
4. **Expanded single-use `.rax` pass-through, unconditional single-return fusion & out-of-line `check_happend`:**
   - Widens `isConsumedImmediatelyFromRax` (skipping up to 2 zero-insn elided ops, accepting no-fp binary ops on either operand, versioned `set_index` with `val_in_rax`, and inlined `.ret`), preserves `.rax` across elided `.get_upval`, and fuses unconditional single-target inlined returns (`allow_ret_fuse == true` only — strictly disabled on guarded/multi-arm dispatch) directly into `call_pc + 1: move tgt, dst_base` or caller `.rax` consumption.
   - Moves hoisted array append checks out-of-line into `DeferredTableSet` via `append_lbl`/`append_aoff`.

### Disassembly & CPU-3 Sustained Benchmark Verification (Freeze #6)

- Hot loop disassembly on `t2` (`ctx = { a, b, m, k, mod }` + 3-read/2-write inlined helper): reduced from Freeze #5 (`~350 insns | [rbp]=~60 (tag1=17) | [r12]=~30 | cmp=19+ jcc=19+`) to **`89 insns | [rbp]=19 (tag1=0) | [r12]=0 | cmp=1 jcc=1 | call=0 | andff=2 | idiv=0`**.
- `bench_f5_patterns.mah` (CPU 3, 4/4 PASS parity):
  - `f5_boxed_tonumber_inlined_3r2w`: **`12.85 ms`** vs JIT `23.16 ms` (**`1.80x`** vs JIT, `1.72x` vs prev)
  - `f5_ctx_field_arr_inlined_3r2w`: **`7.49 ms`** vs JIT `26.87 ms` (**`3.59x`** vs JIT, `2.67x` vs prev)
  - `f5_large_helper_110ops_3r2w`: **`46.61 ms`** vs JIT `88.63 ms` (**`1.90x`** vs JIT, `1.48x` vs prev)
  - `f5_boxed_records_arr_3r2w`: **`10.72 ms`** vs JIT `72.41 ms` (**`6.75x`** vs JIT, `2.35x` vs prev)

### Freeze #6 Candidate Bundle & Verification Gates (All Green on Final Binary)

- Safe `aot-compile` SHA-256: `6a7c1764630ba752ef4df9640f2c1a9dba2d07f456a0b25d43ec459c5163d185`
- Fast `aot-compile-peer` SHA-256: `1b8375c502703cd73c747affabec6d84e6b745a2a48fc896c14426b0a2e5c5fe`
- `candidate.tsv` SHA-256: `4ec157e764cefb3bc2d642c33cab151a7f9c1cf953f1bba3bd8c5ee8aeeec499`
- Inventory delta vs `table-fallback-v1/candidate.tsv`: `prev=2783`, `curr=3456`, `+673` (`cross_call_loop*` only), `+0` other, `1` modified (`fn.compile.compile`), `0` removed.
- `zig build aot-test`: **179/179 PASS** (0 leaks; includes new Freeze #6 unit test).
- `zig build test`: **PASS**.
- `aot/whole/test.mah` & `aot/cost/test_source.mah` (including `test_cross_call_loop.mah` #1-#30 and `test_closures.mah` `sibling-multiret`): **PASS**.
- `9/9 aot/whole/examples/*.mah`: **byte-identical** (`Safe == Fast == Phase 2C sealed` `6ab6173b...`).
- `gate6_profile.mah`: **`GATE6_AUDIT_OK`**.
- `score_cross_call_loop.mah` (`score5.dJly8NQo`): **17/17 PASS**, `SAFE_FAST_IDENTICAL 17/17`, **0 JIT losses**.
- `bench_f2_patterns.mah` (0 fails), `bench_f3_patterns.mah` (0 fails), `bench_f4_patterns.mah` (7/7 parity OK, 5/5 core `1.12x-4.71x` vs JIT), `bench_f5_patterns.mah` (4/4 PASS `1.80x-6.75x` vs JIT).
- `zig test aot/trials/inventory.zig`, `aot/trials/test.mah` (89/89), trial checker pin diff (`b04ba1ca`), `zig fmt --check aot/whole`, `just fmt-check`: **ALL PASS**.

### Unseen Private Holdout Result (Attested & Sealed)

- Independent unseen private holdout (`--preset cross-call-loop-v1`, attested in `../aot-open-corpus` at `d1f4a4cb92e60305da3b3200574f9e2b33ba7ee7`): **53/53 PASS** (`10/10` timed across all 6 regimes + `43/43` boundary/semantic/error-parity checks including `6/6` `error_traceback_exact`), **0 refusals**, **0 wrong outputs**, **0 `JIT PROCESS FAILURE`s**, **0 `tier0`/`jit` regressions**.
- Warm speedups vs `--jit-native`: **`1.16x-13.43x`** (`10/10` wins); cold speedups vs `--jit-native`: **`1.24x-13.45x`** (`10/10` wins); **`9/10`** also beat Phase 2C `previous` (`1.14x-19.77x` warm).
- Peak RSS: **`192-1,728 KiB`** vs `--jit-native` **`5,904-15,888 KiB`** (`9.2x-30.7x` smaller); syscalls: **`5-47`** vs `--jit-native` **`73-404`**.
- Delivered verbatim artifacts:
  - `private.tsv`: `0cdfd4a60f2bbe7be30393a3ef90243c2212660c1489ddd7153e430dac430768`
  - `private.sha256`: `4e8b7b376722a9b8a1e50ea8bb7ea15a04a9bcee37f290ed729c41994e38051b`

## Concrete Determinism/Replay-Safe JIT Transfer Candidates (Phases 1–3)

Every candidate below is a pure deterministic function of IR/guard state and byte-for-byte replay-safe (zero wall-clock, RNG, or raw-address dependence):

1. **Signed floor-div/mod (`//`, `%`) hoisted `mulq` reciprocal & 1-entry divisor cache (`G2b` -> `src/nativegen_emit.zig`):**
   - Replace per-iteration hardware `cqo; idiv` in JIT traces with a constant `mulq` magic-multiplier sequence for constant non-zero divisors (handling `INT64_MIN // -1` explicitly), and a deterministic per-trace 1-entry `(divisor, magic, shift)` cache slot for loop-invariant non-constant divisors.
2. **Strict non-FMA AVX2 trace vectorization for counted dense-array loops (`G1`, `G3` -> `src/trace_ir.zig` / `src/nativegen_emit.zig`):**
   - For inner counted traces over proved homogeneous dense `i64`/`f64` arrays with runtime alias/overlap guards, emit 4-wide `vpmuldq` (narrow `i32` guard) / `3x vpmuludq` (`i64`) and non-FMA `vmulpd`/`vaddpd`/`vsubpd`/`vdivpd`/`vsqrtpd` + ordered left-to-right `vaddsd` lane folds, preserving exact bit-for-bit 8-mode equivalence and replay.
3. **Read-only table-field & dense-array header hoisting across non-aliasing trace calls (`G4` -> `src/trace_opt.zig`):**
   - Hoist immutable config record slots and dense-array `(data_ptr, len)` pairs across pure or non-aliasing sub-trace/helper calls using deterministic site/shape write sets.
4. **Compact flat-record field offset tables & SwissTable 16-wide `vpmovmskb` hash probing (`Phase 2A` / `Phase 2C` -> `src/table.zig` / `src/nativegen_emit.zig`):**
   - Replace cold probe sequences on dynamic string/int tables with 16-wide AVX2 control-byte probing (`vpmovmskb`) and split `tag[]`/`val[]` arrays without changing iteration order or determinism.
5. **Loop-local non-escaping scratch table reset-in-place (`Phase 2C Class A` / `Phase 3` -> `src/trace_opt.zig` / `src/gc.zig`):**
   - Reuse proven non-escaping short-lived table/record headers in place across iterations and non-recursive inlined calls, eliminating GC allocation pressure and syscall churn deterministically.
