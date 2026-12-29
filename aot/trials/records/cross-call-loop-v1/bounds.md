# cross-call-loop-v1 — Gate 4 Bounds, Proofs & Controlled Swaps

## 1. Exact Mathematical Proofs & Finite Strategy Search (`aot/bounds/cross-call-loop-v1/search.zig`)

`aot/bounds/cross-call-loop-v1/search.zig` (`zig test`: **3/3 PASS**; stdout captured verbatim in `bounds.tsv`) formally proves and bounds the Phase 3 strategy grammar:

1. **4× `vpmuludq` AVX2 64×64→64 High-Product Equivalence (`mulhiU64Avx2Model == mulhiU64`):**
   - Verified bit-for-bit across all boundary pairs (`0`, `1`, `2^32-1`, `2^32`, `2^63-1`, `2^63`, `2^64-1`, golden-ratio/splitmix constants).
2. **Branchless Signed 64-Bit Floor Division (`floorDivRecip == floorDivRef`):**
   - For any non-zero `d` with `|d| >= 2`:
     - Power-of-two `d = +2^k`: arithmetic shift right `x >> k` is exact mathematical `floor(x / 2^k)` for all `i64`.
     - Power-of-two `d = -2^k`: `s = (x > 0) ? -1 : 0`, `y = -x`, `((y ^ s) >> k) ^ s` is exact for all `i64` including `INT64_MIN`.
     - General `d > 0` (`d >= 3`): `l = ceil(log2(d))`, `m = floor(2^(63 + l) / d) + 1`, `s = x >> 63`, `q = (mulhi(x ^ s, m) >> (l - 1)) ^ s`. Because `x ^ s in [0, 2^63 - 1]`, the approximation error never crosses a quotient boundary.
     - General `d < 0` (`d <= -3`): `s = (x > 0) ? -1 : 0`, `y = -x`, `q = (mulhi(y ^ s, m) >> (l - 1)) ^ s`.
   - Exhaustively checked in `zig test` over `INT64_MIN`, `INT64_MIN + {1,2,7}`, `INT64_MAX - {0,1,7}`, `±2^40`, `±2^30 ± {0,7}`, and every `(x, d)` in `[-256..256] × ([-128..-2] ∪ [2..128])`.
   - Vectorizes 4-wide in AVX2 (`4× vpmuludq` + `vpaddq`/`vpsrlq`/`vpxor`) with zero branches, zero division instructions, and zero correction steps.
3. **Pareto Grammar Selection (`bounds.tsv`):**
   - Evaluates 15 strategy candidates across 4 orthogonal axes (`int_affine`, `int_floordiv`, `fp_blend`, `cross_call`), explicitly rejecting Rule Z-6 fixture shortcuts (`bench_affine_compose_jump`, `bench_rec_trajectory_merge`), illegal IEEE-754 transforms (`illegal_fma_or_reassoc`), and unsound alias/effect transforms (`avx2_unguarded_overlap`, `unsound_hoist_across_stateful`).
   - Total estimated `.text` across all admitted general winners + scalar companion is `3,540 B` (well under the 16 KiB object cap; the full standalone `general/entry.c` witness with all dispatch paths and validation is `9,282 B` at `-O2` / `10,386 B` at `-O3`).

## 2. 100%-General Controlled Witness (`general/entry.c`) Whole-Process Verification

Measured serially on CPU 3 (`seed = 20261229`) against the pinned ReleaseFast VM (`95d357f2...`), recorded in `general-regions.tsv`:

- **Parity:** **76/76** regions matched pinned tier-0 byte-for-byte.
- **JIT Process Losses:** **0 / 76**.
- **Memory & Syscall Audit (`audit.mah`):** **0 memory syscalls**, **0 entry syscalls**, **956 KiB** peak RSS (`940 KiB` anonymous constant across 33 samples on all 4 families `i`/`f`/`c`/`k`), `native-small`: `0 mmap / 0 munmap`, `native-large`: `1 mmap / 1 munmap` (caller only).
- **Speed & Footprint vs `--jit-native` (76/76 regions):**
  - Warm wall-clock: **`8.23×` (`int-recurrence`) to `121.13×` (`fp-sum-n=87381`) faster** than `--jit-native`.
  - Cold wall-clock: **`8.11×` (`int-recurrence`) to `88.42×` (`fp-sum-n=131072`) faster** than `--jit-native`.
  - Peak RSS: **`3.6×` to `36.5×` smaller** (`192–8,064 KiB` vs `6,216–31,624 KiB`).
  - Syscalls: **`6–10`** vs **`108–230`**.

| Representative Region | `own` (ns) | `codex-r2` (ns) | `claude-r2` (ns) | `agy-r2` (ns) | `general` (ns) | `general` Warm vs JIT | Notes |
|---|---:|---:|---:|---:|---:|---:|---|
| `int-affine-n=262144` | 74,379 | 39,284 | 41,658 | 40,396 | **38,703** | **23.56×** | Beats all entrants (single pass; no Z-6 compose) |
| `int-floordiv-n=101944` | 95,870 | 71,223 | 34,585 | 138,299 | **21,511** | **24.6×** | Beats all entrants by `1.61×–6.43×` (AVX2 pow2 shift) |
| `int-floordiv-n=131072` | 603,371 | 91,842 | 44,583* | 177,923 | **66,424** | **23.16×** | `9.08×` vs `own`, `1.38×` vs `codex-r2` (*`claude-r2` uses Z-6 remainder elision) |
| `int-floordiv-const7` | 607,378 | 95,900 | 43,913* | 256,230 | **66,545** | **24.37×** | `9.13×` vs `own`, `1.44×` vs `codex-r2` |
| `fp-clamp-n=262144` | 132,177 | 73,317 | 84,128 | 116,347 | **71,654** | **92.02×** | Beats all entrants (strict non-FMA AVX2) |
| `fp-sum-n=131072` | 83,927 | 59,622 | 69,460 | 78,256 | **54,642** | **111.53×** | Beats all entrants (ordered `vaddsd` fold) |
| `call-hoist-n=65536` | 463,007 | 293,590 | 307,917 | 340,708 | 370,334 (`339,652` branchy) | **52.50×** | Branched dispatch swap recovers `-30.7 µs` |
| `call-stateful` | 275,436 | 88,185 | 85,159 | 83,176 | 106,610 (**`81,503`** branchy) | **55.45×** | Branched dispatch swap **beats all entrants** |
| `call-passes=64` | 120,365 | 90,860 | 109,004 | 113,623 | 158,697 (`111,178` branchy) | **72.14×** | Branched dispatch swap beats `own` & `agy-r2` |
| `call-callback` | 62,898 | 46,627 | 40,777 | 49,433 | **49,683** | **63.56×** | Full flush/reload + `vzeroupper` + 16B align |

## 3. Single-Axis Controlled Swaps (16 Pairs Each on CPU 3, `seed = 20261229`)

Every swap toggled **exactly one** compile-time macro (`#define SWAP_* 1`) on the exact same `general/entry.c` base (`old = general`, `new = swap`; `L` = regions where removing the optimization regressed; `W` = regions where the swap beat `general`; all `sib <= 0.0046`):

| Swap (`new` vs `old=general`) | Rule Isolated | W / L / S | `sib` | Measured Impact | Gate 4 Verdict |
|---|---|---:|---:|---|---|
| `swap-no-avx2-int-vs-general` | G1: Alias-guarded 4-wide AVX2 int affine + fused reduction | `5 / 23 / 48` | `0.0033` | Regresses all 23 int affine/narrow/inplace regions by **`2.16×–2.45×`** (`+116%..+145%`) | **ADMIT G1** |
| `swap-no-avx2-div-vs-general` | G2a: 4-wide AVX2 reciprocal floor-div (vs scalar recip) | `6 / 17 / 53` | `0.0042` | Regresses all 17 vectorizable floordiv regions by **`1.64×–4.51×`** (`+64%..+351%`) | **ADMIT G2a** |
| `swap-hw-idiv-vs-general` | G2b: Hoisted branchless reciprocal (vs hardware `cqo; idiv`) | `5 / 32 / 39` | `0.0039` | Regresses 32 floordiv & call regions by **`3.39×–9.45×`** (`+239%..+845%`); early-fault (`-18%`) & per-element varying divisors confirm hoisting belongs only on loop-invariant or repeating divisors | **ADMIT G2b (invariant/repeating only)** |
| `swap-no-avx2-fp-vs-general` | G3: Strict non-FMA AVX2 FP + ordered `vaddsd` fold | `2 / 21 / 53` | `0.0030` | Regresses all 21 FP regions by **`2.70×–13.86×`** (`+170%..+1286%`) | **ADMIT G3** |
| `swap-no-hoist-vs-general` | G4: Cross-call invariant hoisting & register `LoopState` SROA | `4 / 16 / 56` | `0.0032` | Regresses 16 cross-call regions by up to **`1.35×`** (`+34.8%`) | **ADMIT G4** |
| `swap-branchy-dispatch-vs-general` | G5: Guarded branch tag dispatch vs eager all-4-arm `cmov` | **`21 / 7 / 48`** | `0.0029` | **FALSIFIED eager all-arm `cmov`:** guarded branch dispatch (keeping `cmov` only inside cheap leaf clamps) **IMPROVED 21/21 `call-*` regions by `1.02×–1.62×`** (`call-stateful`: `106.8 -> 81.5 µs`, beating every entrant; `call-passes=64`: `158.9 -> 111.2 µs`) with 0 real regressions (max `+0.8%` noise) | **REFINE G5: Guarded branch dispatch + leaf `cmov` only** |

### Why `swap-branchy-dispatch-vs-general` Was Crucial
Speculatively evaluating all 4 dispatch arms via `cmov` forced the multi-cycle `fdiv_recip_s` (`mulhi` + shift + XOR) arm onto the loop-carried `acc` dependency chain on **100%** of iterations even though that arm is selected on only ~25% of iterations. Guarded branch dispatch keeps expensive or stateful arms off the critical path when unselected, while retaining branchless `cmov` strictly for cheap, side-effect-free leaf operations (such as `min`/`max` clamps and flag toggles).

## 4. Approved General Compiler Rules for Phase 3 Gate 5A (`decision.md`)

1. **G1 (Alias-Guarded Integer Vectorization & Reduction Fusion):** Emit 4-wide AVX2 integer loops (`vpmuldq` when operands are proved narrow `i32`, 3-`vpmuludq` for full 64-bit wrapping) fused with loop-carried reductions whenever pointer/array independence is proved or runtime-guarded (`dst == src || (dst - src) >= 32` bytes), falling back to exact scalar execution on forward overlap (`0 < dst - src < 32`).
2. **G2 (Hoisted Branchless Signed 64-Bit Floor Division & Modulo):**
   - For loop-invariant or repeating non-zero integer divisors `d` (`|d| >= 2`), hoist `Recip(d)` out of the loop and lower `//` and `%` via branchless `(mulhi(y ^ s, m) >> sh) ^ s` (or arithmetic shift for power-of-two `|d|`).
   - Use 4-wide AVX2 `4× vpmuludq` in vectorizable loops (`+64%..+351%` over scalar recip) and scalar `mulq` in loop-carried recurrences and cross-call loops (`+239%..+845%` over `cqo; idiv`).
   - For non-invariant per-element varying divisors without repetition, use fast hardware division (`i32` fast path when operands fit in 32 bits, else 64-bit `idiv`) rather than recomputing a 128-bit reciprocal per element.
3. **G3 (Strict IEEE-754 Non-FMA FP Vectorization & Ordered Accumulation):**
   - Lower element-wise FP arithmetic and comparisons with non-FMA AVX2 (`vmulpd`/`vaddpd`/`vsubpd`, `-ffp-contract=off`) and ordered `vcmpltpd`/`vblendvpd` preserving exact NaN payloads and signed zeros (`-0.0`/`+0.0`).
   - Never reassociate floating-point sums: vectorize the element transform 4-wide, then fold the 4 lanes strictly left-to-right with scalar `vaddsd`.
4. **G4 (Cross-Call Loop Invariant Hoisting & Accumulator Scalar Replacement):**
   - Prove callee purity / read-only parameter sets across direct and small-set inlined/specialized calls inside loops; hoist invariant fields and derived reciprocals into pre-loop registers, scalar-replace mutable loop-carried accumulator state in registers, and flush state strictly on loop exit or before any fault exit.
5. **G5 (Guarded Small-Set Dispatch + Leaf-Only `cmov`):**
   - Lower small closed-set callee/tag dispatch with guarded branches (preventing speculative execution of multi-cycle or effectful arms onto loop-carried chains), keeping branchless `cmov` strictly for cheap, side-effect-free leaf conditionals (clamps, simple masks/flags) and checking faults before mutating state.
6. **G6 (Effect-Barrier & External-Callback Discipline):**
   - Never hoist mutable state across effectful callees or opaque external callbacks.
   - Across stateful mutations, reload affected fields live (and cache derived reciprocals with a 1-entry divisor equality check, invalidated only when the divisor changes).
   - Around opaque external callbacks, flush live scalar-replaced state to memory, emit `vzeroupper` before the SysV call with 16-byte stack alignment, check fault returns immediately, and reload state afterward.
