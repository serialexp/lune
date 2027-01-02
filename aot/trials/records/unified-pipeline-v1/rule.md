# Unified Pipeline v1 + Bool Array v1 — Gate 5A + Gate 6 Freeze #16 Sealed Record

Base `3a6565d7` (`experiment/aot`, post-Checkpoint A mechanical gates & Stage 1 fuzzer `a43e7307`, `unified-pipeline-v1` Gate 4 `15e4e0b2`, and `bool-array-v1` Gates 1–4 `3a6565d7`).

- **Status:**
  - **Archived Freezes #1–#14** (`0b38d92d` .. `59b86646`): all archived intact under `/home/bart/Projects/unified-pipeline-v1-trial-runs/rejected-{1..14}/gate5-candidate/` (`sha256sum -c SHA256SUMS` = `3/3 OK` each). Freeze #14 (`59b86646...`) held `205/206 PASS` across all 4 cohorts (`144/144` across all 3 regression cohorts, `206/206` tier-0 parity, `0` `tier0` RSS regressions) with only 1 workload (`priv_4dcde17ce2a4`, `composed_numeric_pow_vec`) missing `warm_ns` by `+0.80 ms` (`1.02×`).
  - **Archived Freeze #15** (`943d2a5b...`): archived intact at `/home/bart/Projects/unified-pipeline-v1-trial-runs/rejected-15/gate5-candidate/` (`sha256sum -c SHA256SUMS` = `3/3 OK`). Audited pre-seal by `@gilded-jackal` (`VERDICT: BLOCK (WTF?!)`, 4 Critical, 4 High, 4 Medium, 2 Low; 20 repros under `/home/bart/Projects/aot-sealed-audit/wtf-scratch/f15/`).
  - **Attested & Sealed Freeze #16 (`35e89abd...`, write-protected `0555`/`0444` at `/home/bart/Projects/unified-pipeline-v1-trial-runs/gate5-candidate/` — PASSED ALL 4 COHORTS `206/206 PASS` and attested by `@stormy-wolf` in `../aot-open-corpus` commit `41e45fb192f896aaacc2eda7a3beb28030f6c958`):**
    - **All 3 `@gilded-jackal` audit rounds completed under Rule Z-9 (3-round hard cap reached; `C1–C6`, `H1–H5`, `M1–M4`, `L1–L3` ALL fixed and verified):**
      - **Round 3 findings (`C6`, `L3`, `7` repros in `/home/bart/Projects/aot-sealed-audit/wtf-scratch/r17/`), BOTH fixed and verified here:**
        - `C6` (`u_plan.zig`): fixed `tryDetectLanesLoop` `.add_kr`/`.sub_kr`/`.mul_kr` operand decode (`constants[ins.c]` and `readForm(..., ins.b)` instead of swapped `ins.b`/`ins.c`); audited ALL 293 `*_kr`/`*_rk` matches across all 6 files in `aot/whole/` (`u_proof.zig`, `u_ops.zig`, `u_emit.zig`, `u_layout.zig`, `u_cfg.zig`, `u_plan.zig`) confirming 0 other swapped `b`/`c` decodes; replaced the circular `tryDetectLanesLoop` check in `Plan.verify()` with a genuinely independent Z/(2^64) bilinear symbolic verifier (`verifyLanesLoopIndependent`, decoding arithmetic directly via `bc.arithFormOf`); added `C6_natural_2/3`, `C6_min`, a `step != 1` / `step == 1` `_kr` matrix test, and a negative forgery test in `u_test.zig`; added `mode == 61` (`aot_f16_c6_lanes_kr_step`) to `tools/fuzz_gen.zig` and verified `648/648` step-matrix programs (`refuse = 0`, `wrong = 0`).
        - `L3` (`u_avx2.zig`, `u_vec.zig`, `u_plan.zig`): added `VecReduce.sub_mask`, `u_avx2.vsubsd`, and `u_avx2.emitOrderedSubFoldF64`, eliminating the `fp_neg` rewrite on vectorized `f64` subtraction reductions (`traceBinop` & conditional `ArmTrace`) so `sf = sf - x` executes exact x86-64 `vsubsd` and preserves tier-0 `+nan`/`-nan` sign parity across all 3 `bad_va_*.mah` repros in both opt and `--no-opt`; added permanent parity + `sub_mask` forgery tests in `u_test.zig` and `mode == 62` (`aot_f16_l3_vec_f64_sub_nan`) in `tools/fuzz_gen.zig`.
      - **Round 2 findings (`C5`, `H5`, `L1`, `L2`, `15` repros in `wtf-scratch/r16/`) — confirmed FIXED in Round 3 (`116,000` random split-loop programs `0` mismatches/`0` refusals; `30,548` random call/recursion/wrapper programs `0` `PlanInvariantViolation`):**
        - `C5` (`u_plan.zig`, `u_emit.zig`): shared `pub fn plan.canSplitHoistedForLoop` (using `linfo.has_child_loop`) and gated preheader-only fast-loop header narrowing on `!canSplitHoistedForLoop(f, &lp)` inside `computeFastHoistedRefinement` (shared by planning & `Plan.verify()`), retaining slow-header join `fp_pr.block_in[hdr_blk]` for carried `nil` across float/int/bool arrays.
        - `H5` (`u_plan.zig`): O(V+E) flat CSR reverse call graph in `upgradeHasCallsXmm8To11Pins` propagating `preserves_xmm8_to_11 = false` to all transitive callers while locking transitive callees.
        - `L1` (`u_rt.zig`, `u_call_emit.zig`): shared `c_fmod_f64` matching pinned tier-0 `@rem` NaN sign precedence across both opt and `--no-opt`.
        - `L2` (`u_ctrl_emit.zig`): single post-`flushAll()` captured-register sync on open `.ret` (removed duplicate `syncCapturedForOpenRet`).
      - **Round 1 findings (`C1–C4`, `H1–H4`, `M1–M4`, 2 Low, `20` repros in `wtf-scratch/f15/`) — confirmed 20/20 FIXED in Round 2 (`91,461` random vector/hoisting/2D-row programs `0` mismatches/`0` refusals):**
        - `C1` (`u_ctrl_emit.zig`): guarded `.jeq` `int_fast` LHS load against clobbering RHS in `.rax` and fixed swapped `.jlt_k..jge_k` temp selection (audited every `findRegGpr`/`findRegXmm` pair in `aot/whole/`).
        - `C2` + `H4` (`u_ctrl_emit.zig`): routed open `.ret` through existing `rtl.prep_all_res_args`, preserving `ALL_RES_CAP >= 16` forever and cutting `H4_leak_prefix_tail.mah` (4M calls) MaxRSS from `124 MB` -> **`192 KiB`** (flat O(1) RSS in both opt & `--no-opt`).
        - `C3` (`u_proof.zig`): reset `self.last_open_call_exact_one = false` on user-closure open calls and narrowed builtin open calls to `bid != .b_print and bid != .b_error`.
        - `C4` (`u_avx2.zig`): fixed `vsqrtpd`, `vroundpd`, and `vmovmskpd` ModRM `rm` truncation (`@as(u3, @truncate(s))`), audited all VEX/ModRM encoders, and added an exhaustive `16 × 16 = 256` `(dst, src)` encoding test.
        - `H1` (`u_plan.zig` `computeRegTagSlotRead`): marked open `inline_math`, gated `inline_leaf` on non-open calls, and marked all arg tag slots on incomplete `guarded_dispatch`.
        - `H2` (`u_plan.zig` `verifyStackClosures`): added `.lt, .le, .gt, .ge` (audited every allowed `OpCode` in `src/bytecode.zig`).
        - `H3` (`u_plan.zig`): cleared `pcs[clr].dense_kind = null` on `.get_index2` at all 3 hoisting rollback sites.
        - `M1` (`u_cache.zig`, `u_ops.zig`): `allow_comm` NaN-sign guard on `addsd`/`mulsd`.
        - `M2` (`tools/fuzz_gen.zig`, `tools/fuzz.mah`, `tools/test_fuzz.mah`): added 13 new differential fuzz templates (`mode == 50..62`), raising `witness_distinct = 103`, plus `f16_prefix_open_tail_rss` (`36` RSS probes × 2 modes).
        - `M3` & `M4`: honest plain Rule Z-0 disclosure + Bart's 2027-01-02 authorization (`question b0729fa3`) below, with all digests/LOC/tables regenerated from this exact Freeze #16 build.
        - Low #1 (`u_plan.zig` `Plan.verify()` Section 3b1): independent O(V+E) `preserves_xmm8_to_11` certificate check (no circular call).
        - Low #2 (`u_cfg.zig`, `u_layout.zig`, `u_plan.zig`, `u_emit.zig`): eliminated O(L²)/O(N·L)/quadratic edge-dedupe & worklist bottlenecks (`1,600`-table / `3,200`-loop fixture compiles in `0.34s` wall).
    - **42/42 `wtf-scratch/{r17,r16,f15}/` audit repros PASS** (`7/7` `r17/` + `15/15` `r16/` + `20/20` `f15/`) in BOTH full-opt and `--no-opt` against pinned VM (`95d357f2...`); **240/240 PASS** in `just aot-test` (0 leaks, incl. 15 new permanent Freeze #16 parity & independent `Plan.verify()` forgery tests).

## 0. Plain Rule Z-0 Disclosure & Operator Authorization (M3)

In strict compliance with Rule Z-0 ("Say plainly what has not been through a trial whenever reporting it"), the unified 9-stratum compiler incorporates the trialed architectures of `unified-pipeline-v1` (Gates 1–4 `15e4e0b2`), `bool-array-v1` (Gates 1–4 `3a6565d7`), and the prior sealed cohorts (`cli-number-v1`, `dense-loop-v1`, `dense-alloc-v1`, `record-shape-v1`, `call-closure-v1`, `table-fallback-v1`, `cross-call-loop-v1`), **AND** the following emitted-codegen refinements added during Freezes #3–#15 and Freeze #16 **did NOT go through their own standalone `aot-native-trial` provider rounds**:

- **Freezes #3–#12 codegen refinements:** frame zeroing refinements, multi-object XMM/GPR closed-record `PromotedField`, widened `HoistedDenseSlot` (up to 8–16 tables, affine `scale`, record-field / upvalue / 2D `.get_index2` row hoisting, `hoisted_f64_consts`, `promoted_cells`, `hoisted_fast_version`), `reg_tag_slot_read` dead tag-store elision, `InlineMathMode` scalar math lowering, `LanesPlan` 4-lane scalar recurrence, widened `isInlinableLeaf`/`Depth`, macro-fused `for_loop`/branch/`needs_all_res` return lowering, `Ctx.LOOP_WARM_MASK`-gated `emitTouchCodeRangeAndVzeroupper` Zen 5 cold-stall mitigation, and `emitPowF64` / scalar `pow` 0-ULP fast paths.
- **Freeze #13 codegen refinements:** `VecArrSource` (`.upval`/`.record_field`/`.tbl_row`), `VecReduce.allow_int_entry`, AVX2 `vpxor256+vcmppd+vpandn` pow guards, preheader `VecConstKind` hoisting & `VecRegAlloc` pinning, `single_use_blk_temp`, 1-insn `lea`/`imul` int-imm ops, and dynamic `TAG_INT | TAG_FLOAT` `pow` fast paths.
- **Freeze #14 codegen refinements:** `hoisted_fast_version` 257-PC span, 1..4 XMM inlined returns, `rec_field_write_mask`, `neg_iv`, preheader LICM (`lp.licm_pcs`), scoped `copy_src` call invalidation, `HoistedBaseExpr`, branchless `cmove` `.boxed9` reads, and deferred `rk`/`kr` RIP/hoisted FP ops.
- **Freeze #15 codegen refinements:** `reg_zero_end_bytes` minimal liveness-driven prologue zeroing, 4-bit `saved_callee_mask` minimal callee-saved GPR save/restore, O(V+E) acyclic `bounded_stack` stack-check elision, depth-4 & recursive-caller & small constant-bound single-loop leaf inlining (`MAX_INLINE_DEPTH = 4`, `singleLoopHasSmallConstBounds`), `dead_def` elimination for dead `.get_upval`/`.move`, 6-param / 2-ret `direct_reg_abi` + `DirectRetKind` + fallthrough std-ABI adapter (`direct_has_std_adapter`) + complete-coverage direct-ABI `guarded_dispatch`, transitive `needs_all_res` over zero-prefix open tail calls, and whole-program `preserves_xmm8_to_11` unlocking `xmm8..11` + callee-saved GPR pinning in `has_calls` loops.
- **Freeze #16 correctness/memory codegen fixes:** open `.ret` routed through `rtl.prep_all_res_args` (`ensure_all_res` in-place shift, preserving `ALL_RES_CAP >= 16` & O(1) RSS), `allow_comm` NaN-sign guard on `addsd`/`mulsd`, shared `c_fmod_f64` NaN-sign precedence (`L1`), single post-`flushAll()` open-ret captured-register sync (`L2`), and exact `vsubsd` / `emitOrderedSubFoldF64` (`VecReduce.sub_mask`) for vectorized `f64` subtraction reductions (`L3`).

**Operator Authorization (2027-01-02, `question b0729fa3`):** Bart explicitly authorized accepting these refinements under `unified-pipeline-v1`:

> "If it’s still a single compiler and the final result went through the proper trials lets accept it. We can hardly restart from round 3"

The compiler remains **one** unified single-pipeline compiler (`just aot-arch-gate` = 0 violations across 34 files under `aot/whole/`), completed all 3 `@gilded-jackal` audit rounds under Rule Z-9 (`C1–C6`, `H1–H5`, `M1–M4`, `L1–L3` all resolved with permanent tests and fuzzer coverage), and passed full `@stormy-wolf` 4-cohort unseen holdout & chronological regression scoring (**206/206 PASS**, attested in `../aot-open-corpus` commit `41e45fb192f896aaacc2eda7a3beb28030f6c958`).

- **Scope & Refusals (Rule Z-0):**
  - **Builtins & untrialed ops:** `print`, `tonumber`, `type`, `error`, `arg`, and `math.{abs,min,max,floor,ceil,sqrt,fmod,huge,pi,mininteger,maxinteger}` are supported; untrialed `math.*` members, `string.*`, `table.*`, `..`, `tostring`, `raw*`, `select`, `assert`, `io.write`, `string.format`, `pairs`/`ipairs`/`next`, varargs, `pcall`/`xpcall`, and builtin functions used as first-class values are refused cleanly with `UnsupportedOperation` + source line.
  - Assigning into a builtin library table (`math.abs = ...`, `arg[1] = ...`) is refused with `UnsupportedBuiltinAssignment` + source line (`N3`).
  - Loop allocations whose lifetime is not proved are refused with `UnprovedAllocationLifetime` / `UnprovedTableLifetime` + source line (conservative; no tracing GC).
  - Follow-up trials logged in `TODO.md`: `str-ops-v1`, `table-stdlib-v1`, `globals-v1`, `display-fmt-v1`, `builtin-values-v1`.

- **Digests (every receipt below comes from this exact immutable Freeze #16 build, zero drift):**
  - ReleaseSafe `.zig-cache/aot-compile` (= `gate5-candidate/aot-compile`, `0555`): `35e89abd890d8117b4eece305f60b143f76fcfbea8132a6b69da500d29d9a3f7`
  - ReleaseFast `.zig-cache/aot-compile-peer` (= `gate5-candidate/aot-compile-peer`, `0555`): `536ba75ed6a516b77e658d38eeb97607908ec2d1e0c0f9007cca9015fe08ca4b`
  - Pinned Reference VM (`/home/bart/Projects/cli-number-v1-trial-runs/gate1-vm/mahina`, `0555`): `95d357f227346b07384ea296eb7f8457f2f3b0e5fb278b0f08cc2554c37d15e7`
  - `tools/fuzz_gen.zig`: `a931b96504a3b5bd4bbad4bb625e41bb7f13637ae001322f7388aa4ff88589a2`
  - `tools/fuzz.mah`: `fc8db5e5264630bc501507fda3c101a014380b12bdd6921aadfaa9d69a85135c`
  - `aot/trials/records/unified-pipeline-v1/candidate.tsv` (= `gate5-candidate/candidate.tsv`, `0444`, 1,845 lines = binary header + 1,844 sorted decls, `LC_ALL=C sort -c` = PASS): `a500a6c60cf16658a015597de9c81df0f1b4c0593db9389203c3e6ef35c8c0b4`
  - `/home/bart/Projects/unified-pipeline-v1-trial-runs/receipts/arch-gate.tsv`: `be65b53255b05194f5c67468a7d443406aa4db9fb3c52b672585c28babcf4af9`
  - `/home/bart/Projects/unified-pipeline-v1-trial-runs/receipts/aot-test.tsv`: `0613ec0e91c4cd9405fc71248b8b6a9abf0bf3dba5e9b3d742b99b49c34c9231`
  - `/home/bart/Projects/unified-pipeline-v1-trial-runs/receipts/gate5-parity.tsv`: `7ad8e33ed8e4b5753812f6c16dfe09b95aa6ba0b68cc38ae8c9e628b7c800c2c`
  - `/home/bart/Projects/unified-pipeline-v1-trial-runs/receipts/fuzz.tsv`: `e86d18048cbee1ddcfb6bea7321f29bd45d0de59045719f5c275b273ad8151a3`
  - `/home/bart/Projects/unified-pipeline-v1-trial-runs/receipts/gate6_pairs.tsv`: `2d2257d296e791d3622d231dbe4eee2a4b684fd16e5362217217165f4e254b33`
  - `aot/trials/records/unified-pipeline-v1/public.tsv`: `56b19dd4e5e5209dcb8757e471aa651cc3727b75b284665c96d0deaf55de864e`
  - `aot/trials/records/unified-pipeline-v1/unrelated.tsv`: `3ff7750f0095c01a0d7235fe7ff61af5b391f86be99ace7180913782ff576747`
  - `/home/bart/Projects/unified-pipeline-v1-trial-runs/receipts/transfer-regions.tsv`: `7bd78e5100692710026dc515ba7de1d189b4541e79f5efc18a81d4ea1183ae6d`
  - `aot/trials/records/unified-pipeline-v1/private.tsv` (attested verbatim from `private-score/`): `9fdec479f36fd6f76e4bedea0db8fe9fb5858257e4196ecc311514e49379a0cc`
  - `aot/trials/records/unified-pipeline-v1/private.sha256` (attested in `../aot-open-corpus` `41e45fb192f896aaacc2eda7a3beb28030f6c958`): `befce4c84b3a4899a4f542114c9bf9b301131a968a662103e4fccb1c40aef669`
  - `aot/trials/records/unified-pipeline-v1/regression-3cohort.tsv` (attested verbatim from `private-score/`): `d9b10bbaaafe557300367ff2461dc1054f522b56c81ff9589ab2ab068681a45a`

## 1. Architecture & LOC Summary (`docs/design/94-unified-aot-pipeline.md`, Rule Z-7)

Replaced the 5 overlapping whole-program compilers, legacy fallback, and 4 top-level `cli_*` dispatch arms with **ONE** unified, strictly acyclic 9-stratum whole-program compiler pipeline (`aot/whole/compile.zig` -> `u_compile.zig`, 0 fallback arms, Decision D1 Option A):

| Stratum | Module(s) | LOC | Role |
|---|---|---:|---|
| 0 | `u_cfg.zig` | 925 | Bytecode validation, O(L log L) CFG & natural loop discovery (`has_child_loop`, O(body) `pc_loop_id`), upvalue & call graph extraction, exact stdlib allowlist & `N3` refusal |
| 1 | `u_proof.zig` | 3,623 | Interprocedural type/value/alias/effect/liveness/lifetime/border fixed-point proofs, dynamic-width `[]u64` bitsets, `last_open_call_exact_one` (reset on user & multi-ret open calls), monotone edge narrowing, `param_escapes`, `fresh_table_factory_site`, acyclic lifetime proofs |
| 2 | `u_layout.zig` | 3,675 | Frame (`Ctx.LOOP_WARM_MASK`, `FuncLayout.zero_end_bytes`, `reg_zero_end_bytes`), canonical `RecordSchema` interning, table-kind selection (`.bool_1bit`/`.bool_2bit`/`.bool_1byte`/`.dense_i64`/`.dense_f64`/`.boxed9`/`.record`/`.dynamic`), sparse-worklist `analyzeLoopLocalFactoryCall`, 3-phase loop split, `owns_children`, `drop_slot_offs`, `closure_stack_off`, lifetime regions |
| 3 | `u_plan.zig` | 18,929 | Target-independent lowering plan (`G1–G8` + `B1–B7` + `cross-call-loop-v1` + Freezes #3–#16 refinements), shared `canSplitHoistedForLoop`, O(V+E) `bounded_stack` & transitive-caller `preserves_xmm8_to_11`, fixed `tryDetectLanesLoop` `_kr` decode + independent `verifyLanesLoopIndependent`, `VecReduce.sub_mask`, bottom-up `computeRegTagSlotRead`, `HoistedDenseSlot`, `verifyStackClosures`, 4-wide AVX2 DAG vectorizer, truly independent O(V+E) `Plan.verify()`, `--no-opt` toggle |
| 4 | `u_cache.zig` | 3,620 | True `opaque {}` `CheckedAsm` register/flag/edge reconciliation, up to 12 GPR/XMM loop pins, `allow_comm` NaN-sign-preserving float binop helper, `saved_callee_mask`, `InlineRetChain` + `syn_ret_tokens`, lazy write-back `eph_gpr`/`eph_xmm` cache |
| 5 | `u_avx2.zig` | 667 | Controlled VEX/AVX2 instruction encoding bridge (non-FMA IEEE-754, verified 256-pair `ymm0..ymm15` `vsqrtpd`/`vroundpd`/`vmovmskpd`, `vsubsd` + `emitOrderedSubFoldF64`, 4-wide int64/i32 `select`/`abs`/`min`/`max`, 256-bit boolean bitmask ops, `.boxed9` tag checks) |
| 6 | `u_ops.zig` (1,994), `u_table_emit.zig` (1,735), `u_call_emit.zig` (1,421), `u_ctrl_emit.zig` (1,258), `u_vec.zig` (1,505), `u_fault.zig` (866), `u_rt.zig` (6,931) | 15,710 | Single-responsibility Stratum 6 emitters: scalar ops & 0-ULP `pow` (`u_ops.zig`), `.record`/dense/hoisted/2D-row table ops (`u_table_emit.zig`), 6-param/2-ret `direct_reg_abi` & `InlineMathMode` + shared `c_fmod_f64` (`u_call_emit.zig`), macro-fused `for_loop`/branch/single-sync `prep_all_res_args` open `.ret` (`u_ctrl_emit.zig`), 4-wide AVX2 DAG vectorizer with exact `vsubsd` sub reductions (`u_vec.zig`), multi-level `InlineRetChain` tracebacks (`u_fault.zig`), and standalone runtime helpers (`u_rt.zig`) |
| 7 | `u_emit.zig` | 3,573 | Whole-program ELF emission, O(1) `pc_latch_lid`, `reg_zero_end_bytes` & `saved_callee_mask` prologues, `direct_has_std_adapter`, `Ctx.LOOP_WARM_MASK` cold-page touch, preheader-guarded `hoisted_fast_version` (using `plan.canSplitHoistedForLoop`), depth-4/recursive/single-loop inlining |
| 8 | `u_compile.zig` (99), `compile.zig` (73) | 172 | Single public entry point (`u_compile.compile` — zero multi-arm fallback dispatch) |
| Tests | `u_test.zig` | 9,232 | Leak-checked unit, encoding, parity & forgery suite (`just aot-test` **240/240 PASS**, 0 leaks): `B1–B7`, `G1–G8`, Freeze #1–#16 regressions (incl. C1–C6, H1–H5, M1, L1, L3, exhaustive 256-pair `u_avx2` encoding, and independent `C5` split-header, `C6` lanes, `H5` `preserves_xmm8_to_11`, and `L3` `sub_mask` forgery tests) |
| **Total** | **17 files** | **60,126** | **Unified 9-stratum pipeline (50,894 compiler LOC + 9,232 unit/forgery tests, 240/240 PASS)** |

- **Mechanical architecture gate (`just aot-arch-gate`):** `arch_gate: PASS (7/7 self-tests, 0 violations across 34 files under aot/whole/)`.

## 2. Verification Gates (All 24 Gates Run Against Exact Immutable Freeze #16 Build, Zero Post-Suite Drift)

1. `just aot-arch-gate` — **PASS (7/7 tests, 34 files checked under `aot/whole`)**
2. `just aot-test` — **PASS (240/240 tests, 0 leaks)**
3. `zig test tools/fuzz_gen.zig` — **PASS (3/3 tests)**
4. `zig test aot/trials/inventory.zig` — **PASS (2/2 tests)**
5. `aot/check/test_preseal.mah` — **PASS (50/50 cases: 4 valid + 46 fail-closed negatives)**; `candidate.tsv` (1,845 lines) `LC_ALL=C sort -c` = **PASS**
6. `wtf-scratch/{r17,r16,f15}/` (7 + 15 + 20 = 42 audit repros) — **PASS (42/42 in both opt & `--no-opt` vs pinned VM `95d357f2...`)**; `H4_leak_prefix_tail.mah` (4M calls) MaxRSS = **`192 KiB`** (both opt & `--no-opt`); zero ELFs left in `wtf-scratch/`
7. Dedicated `C6` `step != 1` / `step == 1` `_kr` lanes matrix — **PASS (`648/648` distinct programs across `k+w`/`k-w`/`k*w`/`k+i`/`k-i`/`k*i`/`k+s` × 6 steps × 4 reg-pads × 3 const-pads, `refuse = 0`, `wrong = 0`)**
8. `tools/fuzz.mah --gate` (`receipts/fuzz.tsv`, `e86d1804...`) — **PASS (`distinct_executed = 10,747`, `witness_distinct = 103`, `expected_refusals = 27`, `failures = 0`, `mismatches = 0`, `panics = 0`, `crashes = 0`, `rss_check = PASS`: `rss_flat = 68`, `rss_refused = 4`, `rss_failures = 0`, `rss_max_ratio_pct = 102`)**
9. `stress_f6_simd_1080.mah` — **PASS (`1,080/1,080`, `fail = 0`)**
10. `stress_f7_stencil_diff.mah --with-noopt` — **PASS (`2,808/2,808`, `fails = 0`, `noopt_fails = 0`)**
11. `stress_border_1000.mah` — **PASS (`1,350/1,350`, `fails = 0`, all 9 table kinds, `opt == noopt`)**
12. `check_audit75.mah` — **PASS (`code = 0`, 4 expected Rule Z-0 refusals, `repro_68` known tier-0 hash-order diff with `opt == noopt`)**
13. `score_unified_pipeline.mah` (CPU 3 serial) — **PASS (`SCORE_CHECK_OK`, 17/17 `safe == fast`, 17/17 beat `--jit-native` on warm `1.32×–22.99×` & cold `1.82×–22.71×`)**
14. `run_gate6_pairs.mah` (CPU 3 serial) — **PASS (`18/18 safe_eq_fast = true`, total compile time `13,700 -> 13,720 µs` = `1.00×`, `large_24fn.mah` `2,399 -> 2,234 µs` = `1.07×`, peak RSS `5,240 -> 5,148 KiB`)**
15. `prove_cold_zen5_v2.mah` (CPU 3 cold `perf stat`) — **PASS** (`p3_cli_bound_coldpage` warm `71.47` / cold `71.64–72.32 ms` vs r8 `96.01–96.15 ms`, `p3b_cli_bound_sse_coldpage` `41.16` / `38.05–38.18 ms` vs r8 `59.06–59.17 ms`, `p4_tiny_cli_number` `1` majflt)
16. `audit_f15_calls_stack.mah` (CPU 3 `perf stat`, 24 workloads) — **PASS (`code = 0`, `diffs = 0`)**
17. `r2_f1_compile_cubic` (800 functions, 1,600 tables, 3,200 loops) — **PASS (`0.34s` wall)**
18. `aot/cost/test_source.mah` — **PASS**
19. `tools/test_fuzz.mah` — **PASS (7/7 suites, 36 RSS probes × 2 modes)**
20. `aot/blind/test_text.mah` — **PASS**
21. `tools/test_json.mah` — **PASS**
22. `just check-release-lib`, `zig fmt --check aot/whole/ tools/fuzz_gen.zig`, `just fmt-check` — **PASS**
23. `just trial-judge-test` & `zig build test` — **PASS**
24. `just trial-test` — **PASS** (zero post-suite binary drift verified)

## 3. Gate 5A Public + Unrelated Benchmarks (CPU 3, `SCORE_CHECK_OK`, 17/17 `safe == fast`, 0 JIT Losses, 0 `tier0` RSS Regressions)

| Workload | Suite | Cand warm (ms) | Prev warm (ms) | JIT warm (ms) | Warm vs JIT | Cold vs JIT | Cand RSS (KiB) | Prev RSS (KiB) | JIT RSS (KiB) | Cand ELF (B) | Prev ELF (B) | Syscalls (C/P) | Compile µs (C/P) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `up_g1_scratch_pingpong` | public | **0.869** | refused | 19.980 | **22.99×** | **22.71×** | 192 | — | 4,476 | 15,320 | — | 4 / — | 752 / — |
| `up_g2_guarded_dispatch` | public | 0.383 | 0.366 | 3.079 | **8.04×** | **9.76×** | 192 | 192 | 4,608 | 26,056 | 8,801 | 4 / 3 | 721 / 875 |
| `up_g3_swisstable_border` | public | 1.690 | 1.406 | 4.200 | **2.49×** | **2.96×** | 192 | 192 | 4,390 | 44,992 | 30,169 | 4 / 5 | 902 / 940 |
| `up_g4_avx2_stencil` | public | **0.986** | 1.004 | 7.506 | **7.61×** | **6.40×** | **6,168** | 6,172 | 19,278 | 42,768 | 32,878 | 13 / 12 | 867 / 573 |
| `up_g5_pow_divmod` | public | **0.428** | 1.222 | 2.153 | **5.03×** | **6.62×** | 192 | 192 | 4,050 | 26,392 | 23,918 | 4 / 3 | 773 / 589 |
| `up_g6_cross_call_hoist` | public | 0.374 | 0.373 | 1.001 | **2.68×** | **4.83×** | 192 | 192 | 4,462 | 14,936 | 22,472 | 4 / 3 | 643 / 518 |
| `up_g7_closure_multiret` | public | **0.330** | 0.379 | 0.986 | **2.99×** | **5.04×** | 192 | 192 | 4,288 | 15,384 | 22,819 | 4 / 3 | 759 / 644 |
| `up_g8_composed_whole` | public | **0.687** | 3.786 | 4.400 | **6.40×** | **5.94×** | **192** | 2,636 | 5,304 | 43,192 | 26,868 | 4 / 20 | 1,946 / 1,729 |
| `dirty` | unrelated | **0.164** | 0.746 | 3.585 | **21.86×** | **18.87×** | **192** | 960 | 6,424 | 27,832 | 146,624 | 6 / 5 | 1,035 / 1,193 |
| `frames` | unrelated | **0.114** | 0.314 | 2.019 | **17.71×** | **19.23×** | **192** | 960 | 6,430 | 27,256 | 146,176 | 6 / 5 | 933 / 929 |
| `interest` | unrelated | 1.274 | 1.270 | 2.167 | **1.70×** | **2.52×** | 192 | 192 | 4,096 | 13,984 | 143,704 | 4 / 4 | 653 / 694 |
| `inventory` | unrelated | **1.049** | 1.184 | 2.387 | **2.28×** | **3.06×** | 3,072 | 3,062 | 5,590 | 28,600 | 9,179 | 7 / 6 | 1,169 / 756 |
| `oscillator` | unrelated | 2.006 | 1.971 | 2.720 | **1.36×** | **1.97×** | 192 | 192 | 4,130 | 14,184 | 144,480 | 4 / 4 | 607 / 677 |
| `random` | unrelated | 2.034 | 2.031 | 2.681 | **1.32×** | **1.82×** | 192 | 192 | 4,026 | 13,960 | 143,552 | 4 / 4 | 639 / 708 |
| `seating` | unrelated | **0.143** | 0.482 | 3.130 | **21.89×** | **17.52×** | **192** | 1,920 | 8,542 | 26,936 | 145,152 | 6 / 5 | 778 / 864 |
| `sensors` | unrelated | **0.190** | 0.251 | 1.493 | **7.86×** | **10.07×** | 192 | 192 | 4,570 | 29,240 | 9,745 | 4 / 3 | 873 / 495 |
| `survey` | unrelated | **0.625** | 0.742 | 1.611 | **2.58×** | **3.82×** | 1,920 | 1,920 | 5,206 | 28,728 | 9,246 | 6 / 6 | 825 / 506 |

- **Plain disclosure of `candidate` vs `previous` deltas:**
  - **Runtime:** 17/17 beat `--jit-native` on warm (`1.32×–22.99×`) & cold (`1.82×–22.71×`); 11/17 beat `previous` on warm (small `previous` deltas on `up_g2` `0.366 -> 0.383 ms`, `up_g3` `1.406 -> 1.690 ms`, `up_g6` `0.373 -> 0.374 ms`, `interest` `1.270 -> 1.274 ms`, `oscillator` `1.971 -> 2.006 ms`, `random` `2.031 -> 2.034 ms`, and cold-only `up_g4` `1.285 -> 1.370 ms`, `inventory` `1.186 -> 1.219 ms`).
  - **Peak RSS:** `0` regressions vs `tier0` or `jit` across all 17 workloads (`+10 KiB` page rounding on `inventory` vs `previous`: `3,062 -> 3,072 KiB`; `0` others).
  - **Image size:** larger on 8 workloads (`up_g2`, `up_g3`, `up_g4`, `up_g5`, `up_g8`, `inventory`, `sensors`, `survey`), smaller on 8 others (`up_g6`, `up_g7`, `dirty`, `frames`, `interest`, `oscillator`, `random`, `seating` down from `144–147 KB` to `14–28 KB`).
  - **Syscalls:** `+1` (`rt_sigaction(SIGPIPE)`) on 9 workloads; fewer/equal on `up_g3` (`5 -> 4`), `up_g8` (`20 -> 4`), `interest`, `oscillator`, `random`, `survey`.

## 4. Gate 6 Compiler Self-Performance (`receipts/gate6_pairs.tsv`, `2d2257d2...`)

Five alternating AB/BA pairs on CPU 3 against Gate 6 baseline (`6bc96b67...`), 18 fixtures:

- **Safe == Fast:** `18 / 18` (`true`).
- **Total compile time:** `13,700 -> 13,720 µs` (`1.00×`). `large_24fn.mah` `2,399 -> 2,234 µs` (`1.07×`), peak RSS `5,240 -> 5,148 KiB` (`-1.8%`), image `39,632 B`.
- **Refusals:** `loop_cycle_refusal.mah` (`393 µs`, `1,504 KiB`) and `untrialed_io_write.mah` (`322 µs`, `1,312 KiB`). Bounded `cyclic_table_refusal.lua` compiles (`8,550 B`).

## 5. Differential Fuzzing & CPU-3 Call/Stack Audit (Freeze #16)

- **`receipts/fuzz.tsv` (`e86d1804...`):** `status = PASS`, `binary_sha256 = 35e89abd890d8117b4eece305f60b143f76fcfbea8132a6b69da500d29d9a3f7`, `vm_sha256 = 95d357f2...`, `fuzz_gen_sha256 = a931b965...`, `no_opt_checked = true`, `distinct_executed = 10,747`, `witness_distinct = 103`, `expected_refusals = 27`, `unexpected_refusals = 0`, `compiler_panics = 0`, `crashes = 0`, `timeouts = 0`, `truncations = 0`, `mismatches = 0`, `failures = 0`, `rss_check = PASS` (`rss_small_n = 20000`, `rss_large_n = 400000`, `rss_flat = 68`, `rss_refused = 4`, `rss_failures = 0`, `rss_max_ratio_pct = 102`).
- **Families covered:** `F1=3975`, `F2=1611`, `F3=1461`, `F4=3209`, `F5=3902`, `F6=4391`, `F7=2511`, `F8=5015`, `F9=510`.
- **`audit_f15_calls_stack.mah` (CPU 3):** `24/24` workloads pass with `diffs = 0`.

## 6. Attested Unseen Private Holdout & 3-Cohort Regression Results (`@stormy-wolf`, CPU 3 Serial, `206/206 PASS`)

- **Attestation:** `../aot-open-corpus` commit `41e45fb192f896aaacc2eda7a3beb28030f6c958` (`attest/unified-pipeline-v1/private.sha256`, SHA-256 `befce4c84b3a4899a4f542114c9bf9b301131a968a662103e4fccb1c40aef669`).
- **`unified-pipeline-v1` unseen holdout (`private.tsv`, `9fdec479...`): `62/62 PASS`** (`10/10` timed workloads `0.06×–0.77×` warm / `0.06×–0.74×` cold vs `--jit-native`; `52/52` boundary/semantic/error checks; `0` candidate refusals/mismatches; `0` `JIT PROCESS FAILURE`s; `0` `tier0` RSS regressions; all `10/10` timed workloads at `192 KiB` peak RSS vs JIT `5,304–13,944 KiB`):

| Workload ID | Cand warm (ms) | Cand cold (ms) | Prev warm (ms) | JIT warm (ms) | JIT cold (ms) | Warm vs JIT | Cold vs JIT | Cand RSS (KiB) | Cand ELF (B) | Syscalls (C/J) | Compile µs (C/P) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `priv_06ba8df21eb2` | **36.388** | **36.784** | refused | 47.216 | 49.702 | **0.77×** | **0.74×** | 192 | 63,240 | 10 / 106 | 1,394 / — |
| `priv_1ad89efb945b` | **3.992** | **4.492** | refused | 69.667 | 76.177 | **0.06×** | **0.06×** | 192 | 66,480 | 4 / 1,432 | 1,617 / — |
| `priv_1b68f9cd424d` | **8.442** | **8.507** | 15.308 | 54.717 | 56.205 | **0.15×** | **0.15×** | 192 | 70,984 | 4 / 498 | 1,564 / 1,043 |
| `priv_21ab2444d20a` | **3.370** | **3.431** | 2.844 | 56.749 | 57.115 | **0.06×** | **0.06×** | 192 | 70,336 | 6 / 128 | 1,706 / 1,397 |
| `priv_2db04ad1bc11` | **6.634** | **6.634** | 4.756 | 55.622 | 57.829 | **0.12×** | **0.11×** | 192 | 65,256 | 4 / 113 | 1,617 / 1,798 |
| `priv_3dcfccf70fc3` | **6.523** | **6.629** | refused | 59.166 | 59.982 | **0.11×** | **0.11×** | 192 | 81,184 | 4 / 143 | 2,190 / — |
| `priv_43ee9bb1c701` | **9.926** | **9.962** | refused | 60.813 | 64.559 | **0.16×** | **0.15×** | 192 | 47,424 | 4 / 79 | 1,382 / — |
| `priv_73cfcf75020e` | **15.156** | **15.326** | refused | 64.467 | 65.985 | **0.24×** | **0.23×** | 192 | 44,016 | 4 / 65 | 1,316 / — |
| `priv_76dd53867537` | **16.835** | **16.964** | 25.969 | 56.147 | 58.118 | **0.30×** | **0.29×** | 192 | 72,056 | 4 / 97 | 1,387 / 1,360 |
| `priv_8d941a494667` | **21.958** | **21.951** | refused | 49.645 | 49.904 | **0.44×** | **0.44×** | 192 | 66,200 | 10 / 97 | 1,487 / — |

- **3-Cohort Chronological Regression Sample (`regression-3cohort.tsv`, `d9b10bba...`): `144/144 PASS`** (`0` candidate refusals, `0` JIT process failures, `0` `tier0` RSS regressions; both `vs --jit-native` and `vs previous` recorded):
  - `#3 cli-number-v1`: `7` timed + `17` checks = **`24/24 PASS`** (`0.13×–0.25×` warm / `0.09×–0.15×` cold vs JIT; `private_tsv_sha256 = ad6878773f5aa7a11ed7be0b1b76458fb3205378ef3efa2406e450e2f3853328`)
  - `#6 dense-loop-v1`: `10` timed + `57` checks = **`67/67 PASS`** (`0.06×–0.98×` warm / `0.06×–0.92×` cold vs JIT; `private_tsv_sha256 = 25cc6c6e0f0e11d48f6fe8bf3e019e1b1440fc17af934b9b8c909b3d882266ae`)
  - `#10 cross-call-loop-v1`: `10` timed + `43` checks = **`53/53 PASS`** (`0.04×–0.85×` warm / `0.04×–0.84×` cold vs JIT; `private_tsv_sha256 = 56cc94dc572014b01164e339b68fa02b18c1f12cee48628ac159390ca76bd0bf`)
