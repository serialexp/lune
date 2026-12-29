# `cross-call-loop-v1` (Phase 3 Blind Native Trial)

Untimed Gate 1 packet, handwritten x86-64-v3 reference, isolated judge, and
whole-process harness for Phase 3 (`docs/design/93-whole-program-inference.md`):
cross-call loop hoisting, scalar replacement, alias-safe integer/FP array
vectorization (strict non-FMA, non-reassociated IEEE-754), hoisted reciprocal
floor division/modulo, stateful mid-loop mutation discipline, and real external
callbacks.

## Public Packet (Zero-Leak)

- `TASK.md` (`sha256: c1bde2c5360ca52b1f5d85a08dbb29859c95224ac2aaf32619d00b610415d412`)
- `loop.h` (`sha256: 1f3e5c2b9e787eb251d6ff7b3cce5c475a0127599994b4530827b54f2be08e7e`)

Both files specify a standalone Linux x86-64-v3 freestanding SysV AMD64 C17 /
GNU assembly contract with zero mention of Mahina, Lua, JIT, AOT, compilers,
benchmarks, doc 93, or holdouts.

Budgets enforced by `aot/blind/sandbox.mah`:
- `.text <= 16,384 B`
- `.rodata <= 16,384 B`
- Writable static data (`.data` / `.bss`) `== 0 B`
- Stack `<= 32 KiB` (enforced with an `mprotect(PROT_NONE)` guard page in `judge.zig`)
- Zero syscalls (enforced via strict Linux seccomp BPF allowing only `{write, exit, clock_gettime, exit_group}`)
- Compiler flags: `-O3 -std=gnu17 -march=x86-64-v3 -fno-pie -no-pie -ffreestanding -nostdlib -fno-stack-protector -fno-tree-loop-distribute-patterns -ffp-contract=off`

## Exports & Coverage (76 Regions)

Three C ABI exports:
1. `loop_int_pipeline(const LoopIntIn *in, LoopIntOut *out)`:
   - `LOOP_INT_AFFINE` (proved-narrow 32-bit `vpmuldq` vs full 64-bit 2's-complement wrap `vpmuludq`, arbitrary pointer aliasing including forward overlaps `dst = src + 1`, `dst = src + 3`)
   - `LOOP_INT_RECURRENCE` (loop-carried recurrence with exact `floor_mod` + clamp)
   - `LOOP_INT_FLOORDIV` (invariant divisor, constant `7`, and per-element divisor array; `INT64_MIN / -1` wrap; exact `LOOP_DIV_ZERO` prefix preservation)
2. `loop_fp_blend(const LoopFpIn *in, LoopFpOut *out)`:
   - `LOOP_FP_VECTOR_CLAMP` (strict separate non-FMA `mul`/`add`/`sub`, exact IEEE-754 `<` clamp preserving NaN payloads and `-0.0`/`+0.0`)
   - `LOOP_FP_ORDERED_SUM` (strict left-to-right non-reassociated reduction)
   - `LOOP_FP_SELECT` (`(x < y) ? (x + z) : (y - z)` preserving NaN/`-0.0` polarity + arbitrary aliasing)
3. `loop_cross_call(const LoopCallIn *in, LoopCallOut *out)`:
   - `LOOP_CALL_PURE_HOIST` (4-way closed tagged dispatch over 32-byte `LoopRecord` array with hoistable `LoopParams` and scalar-replaceable `LoopState`)
   - `LOOP_CALL_STATEFUL_EFFECT` (mid-loop mutations of `params->{bias,scale,divisor}` forbidding unsafe hoisting, plus exact `LOOP_DIV_ZERO` fault prefix)
   - `LOOP_CALL_CALLBACK` (real opaque function-pointer callback testing flush/reload, 16-byte stack alignment, and fault propagation)

76 regions total:
- 60 endpoint-inclusive axis anchors (`int-affine-n` `0..262144`, `int-floordiv-n` `0..131072`, `fp-clamp-n` `0..262144`, `fp-sum-n` `0..131072`, `call-hoist-n` `0..65536`, `call-passes` `1..64`)
- 16 mixed seeded regimes (`int-tails`, `int-narrow-simd`, `int-wide-wrap`, `int-alias-inplace`, `int-alias-overlap1`, `int-alias-overlap3`, `int-recurrence`, `int-floordiv-const7`, `int-floordiv-array`, `int-floordiv-fault`, `fp-ieee-traps`, `fp-cancel-order`, `fp-select-alias`, `call-stateful`, `call-stateful-fault`, `call-callback`)

## Reference Implementation (`reference/entry.S`)

Handwritten x86-64-v3 (`AVX2` + `BMI2` + `CMOV` + `vzeroupper`, `sha256: 24230c68eeb64534a5c84bc585c89fa64def97f34966c46e784c9d2df99313b0`):
- `.text`: **4,722 B** (`<= 16,384 B`)
- `.rodata`: **88 B** (`<= 16,384 B`)
- `.data`: **0 B**, `.bss`: **0 B**, **0** undefined symbols
- Stripped standalone ELF (`caller.S + reference.o`): **7,240 B**
- Stripped audit ELF (`audit.S + reference.o`): **12,880 B**

## Untimed Gate 1 Verification Summary

Verified via `aot/blind/test_cross_call_loop.mah` (ZERO CPU-3 timing, ZERO provider calls, `local_only = true` in `aot/blind/workloads.mah`):
- `zig test` on `cases.zig` and `judge.zig` (`just trial-judge-test`): PASS
- Isolated Bubblewrap `judge 1 verify` and `judge 4294967295 verify`: 76/76 regions + argument/ABI/IEEE/alias/callback-alignment checks PASS on both seeds
- `sandbox.compiled` + freestanding standalone `caller.S` link: PASS
- Independent strict C17 scalar reference compiled with packet flags: 76/76 + `verifyExtra` PASS
- All 5 negative-audit classes rejected cleanly:
  1. FMA contraction (`bad_fma` -> `WrongFpResult`) and FP reassociation (`bad_reassoc` -> `WrongFpResult`)
  2. NaN branch polarity violation (`bad_nan` -> `WrongFpResult`)
  3. Unsound forward-overlap vectorization (`bad_alias` -> `WrongIntResult`)
  4. ABI clobber (`BadAbi`), 32 KiB guarded-stack overflow (`SIGSEGV`), forbidden syscall (`SIGSYS`)
  5. Budget overflow via `sandbox.compiled` (`.text > 16384` -> `object budget`, `.rodata > 16384` -> `object budget`, `.bss > 0` -> `mutable static data`)
- `audit.mah`: 0 memory syscalls across `i`/`f`/`c`/`k`, constant anonymous RSS across 33 samples (`940–944 KiB`), `native-small` = 0 mmap / 0 munmap, `native-large` = 1 caller mmap / 1 munmap (0 entry syscalls)
- Full-transcript pinned tier-0 parity (`process.mah verify-full`): 76/76 regions byte-for-byte identical on BOTH `seed=1` and `seed=4294967295`
- `report.mah` reducer verified with synthetic 76-region samples (no CPU-3 timing)
