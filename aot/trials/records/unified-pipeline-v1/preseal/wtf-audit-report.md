# Pre-Seal Hostile "WTF?!" Audit Closure (`unified-pipeline-v1`, Rule Z-9)

- **Implementer:** `@lively-badger` (`antigravity-neon`)
- **Independent Reviewer:** `@gilded-jackal` (`claude-opus`)
- **Rounds completed:** 3 / 3 (Rule Z-9 hard cap reached; all Critical, High, Medium, and Low findings fixed and verified with permanent unit/forgery tests and fuzzer coverage).
- **Final candidate:** Freeze #16 (`aot-compile` `35e89abd890d8117b4eece305f60b143f76fcfbea8132a6b69da500d29d9a3f7`, `candidate.tsv` `a500a6c60cf16658a015597de9c81df0f1b4c0593db9389203c3e6ef35c8c0b4`).

## Round 1 (Freeze #15, 20 repros in `wtf-scratch/f15/` — confirmed 20/20 FIXED in Round 2)
- `C1` (`u_ctrl_emit.zig`): guarded `.jeq` `int_fast` LHS load against `.rax` RHS clobber; fixed swapped `.jlt_k..jge_k` temp selection; audited every `findRegGpr`/`findRegXmm` pair.
- `C2` + `H4` (`u_ctrl_emit.zig`): routed open `.ret` through `rtl.prep_all_res_args`, preserving `ALL_RES_CAP >= 16` and O(1) `192 KiB` MaxRSS on 4M calls (opt & `--no-opt`).
- `C3` (`u_proof.zig`): reset `last_open_call_exact_one = false` on user-closure and `print`/`error` open calls.
- `C4` (`u_avx2.zig`): fixed `vsqrtpd`/`vroundpd`/`vmovmskpd` ModRM `rm` 3-bit truncation + exhaustive `16x16` encoding test.
- `H1` (`u_plan.zig`): fixed `computeRegTagSlotRead` for open `inline_math`, `inline_leaf`, and incomplete `guarded_dispatch`.
- `H2` (`u_plan.zig`): added `.lt/.le/.gt/.ge` to `verifyStackClosures` after full `OpCode` audit.
- `H3` (`u_plan.zig`): cleared `pcs[clr].dense_kind = null` on `.get_index2` across all 3 hoisting rollback sites.
- `M1`–`M4`, Low #1–#2: `allow_comm` NaN-sign guard, 13 new fuzzer templates (`mode 50..62`), plain Rule Z-0 disclosure + Bart's 2027-01-02 `question b0729fa3` authorization, independent O(V+E) `preserves_xmm8_to_11` verifier, O(L log L)/O(V+E) compile scaling (`0.34s` on 800-fn/3,200-loop fixture).

## Round 2 (15 repros in `wtf-scratch/r16/` — confirmed FIXED in Round 3: 116k split-loop + 30.5k call programs, 0 failures)
- `C5` (`u_plan.zig`, `u_emit.zig`): shared `plan.canSplitHoistedForLoop` (`linfo.has_child_loop`) gating preheader-only fast-loop header narrowing so slow-head carried `nil` is preserved.
- `H5` (`u_plan.zig`): O(V+E) flat CSR reverse call-graph propagation in `upgradeHasCallsXmm8To11Pins`.
- `L1` (`u_rt.zig`, `u_call_emit.zig`): shared `c_fmod_f64` matching tier-0 `@rem` NaN sign precedence.
- `L2` (`u_ctrl_emit.zig`): removed duplicate `syncCapturedForOpenRet` on open `.ret`.

## Round 3 (7 repros in `wtf-scratch/r17/` — fixed and verified in Freeze #16)
- `C6` (`u_plan.zig`): fixed swapped `ins.b`/`ins.c` on `.add_kr`/`.sub_kr`/`.mul_kr` in `tryDetectLanesLoop`; audited all 293 `*_kr`/`*_rk` occurrences across all 6 `aot/whole/` files (0 other swaps); replaced circular verifier with independent Z/(2^64) bilinear symbolic `verifyLanesLoopIndependent`; verified `648/648` `step != 1`/`step == 1` `_kr` matrix (`0` refuse / `0` wrong) + permanent unit/forgery tests + `fuzz_gen.zig` `mode == 61`.
- `L3` (`u_avx2.zig`, `u_vec.zig`, `u_plan.zig`): added `VecReduce.sub_mask`, `vsubsd`, and `emitOrderedSubFoldF64`, eliminating `fp_neg` rewrites on vectorized `f64` subtraction reductions to preserve exact `+nan`/`-nan` sign parity + permanent unit/forgery tests + `fuzz_gen.zig` `mode == 62`.
- Verified `42/42` `wtf-scratch/{r17,r16,f15}` repros PASS in both opt and `--no-opt` against pinned VM `95d357f2...`, `240/240` `just aot-test` PASS (0 leaks), `10,747` fuzz seeds PASS (`0` failures).
