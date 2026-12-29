# cross-call-loop-v1 — Gate 4 Decision Ledger (Rule Z-6)

## Status

- **Gate 1–4 Complete.** Stopping at HARD STOP before Gate 5A (`aot/whole/**` compiler edits).
- **Paid provider budget:** `7 / 7` spent (`3` R1 + `3` R2 + `1` synthesis, `0` retries).
- **General witness (`general/entry.c`):** `76/76` pinned tier-0 byte-for-byte parity, `0` JIT process losses, `8.23×–121.13×` warm and `8.11×–88.42×` cold vs `--jit-native`, `3.6×–36.5×` smaller RSS, `0` entry syscalls.

## Admitted 100%-General Compiler Rules (For Phase 3 Gate 5A)

| ID | Rule | Gate 4 Evidence |
|---|---|---|
| **G1** | Alias-guarded 4-wide AVX2 integer loops (`vpmuldq` narrow / 3-`vpmuludq` wide) + fused single-pass reductions + exact scalar fallback on forward overlap `0 < dst - src < 32` | `swap-no-avx2-int-vs-general`: `L=23/76`, `2.16×–2.45×` regression when disabled (`sib=0.0033`) |
| **G2a** | 4-wide AVX2 branchless signed 64-bit floor-div/mod via `4× vpmuludq` (`(mulhi(y ^ s, m) >> sh) ^ s`) + AVX2 pow2 shift on vectorizable loops | `swap-no-avx2-div-vs-general`: `L=17/76`, `1.64×–4.51×` regression when disabled (`sib=0.0042`); `search.zig` exhaustive proof `3/3 PASS` |
| **G2b** | Scalar hoisted branchless signed 64-bit reciprocal floor-div/mod for loop-invariant & repeating divisors (recurrences, cross-call loops); fast hardware `idiv` for uncached per-element varying divisors | `swap-hw-idiv-vs-general`: `L=32/76`, `3.39×–9.45×` regression when disabled (`sib=0.0039`); `general-vs-own`: `9.08×–9.28×` speedup |
| **G3** | Strict non-FMA AVX2 FP vectorization (`vmulpd`/`vaddpd`/`vsubpd`, ordered `vcmpltpd`/`vblendvpd` preserving NaN & `-0.0`) + strictly ordered left-to-right `vaddsd` scalar fold | `swap-no-avx2-fp-vs-general`: `L=21/76`, `2.70×–13.86×` regression when disabled (`sib=0.0030`); beats all entrants on `fp-clamp-n=262144` & `fp-sum-n=131072` |
| **G4** | Cross-call loop invariant hoisting (read-only params + derived reciprocals) & register scalar replacement of loop-carried state (flushed on exit/fault) | `swap-no-hoist-vs-general`: `L=16/76`, up to `1.35×` regression when disabled (`sib=0.0032`) |
| **G5** | Guarded branch dispatch for small closed-set callees/tags with multi-cycle or effectful arms, reserving branchless `cmov` strictly for cheap, side-effect-free leaf operations (clamps/flags) | `swap-branchy-dispatch-vs-general`: `W=21/76` (`1.02×–1.62×` faster across 21/21 `call-*` regions vs eager all-arm `cmov`, `call-stateful` `81.5 µs` beats all entrants, `sib=0.0029`) |
| **G6** | Strict effect-barrier & callback discipline: live reload + 1-entry divisor cache across stateful mutations; flush/reload + `vzeroupper` + 16-byte stack align + immediate fault check across opaque callbacks | Verified `76/76` parity + `audit.mah` `0` leaks / `0` entry syscalls + `search.zig` soundness gate |

## Rejected Techniques (Do NOT Land in Phase 3 Compiler)

| Technique | Seen In | Reason Rejected |
|---|---|---|
| Multi-pass affine composition `f^P(x) = A_P*x + C_P` | `codex-r2`, `claude-r2`, `synthesis` | **Rule Z-6:** contract-specific algebraic collapse of pure affine pass loops |
| Forward-overlap `m*k` power-jumping (`dst[i] = f^m(dst[i - m*k])`) | `codex-r2`, `claude-r2`, `synthesis` | **Rule Z-6:** fixture-specific recurrence jump |
| Recurrence trajectory-merge early exit (`if (c == dst[i]) break`) | `claude-r2` | **Rule Z-6:** contract-specific fixed-point shortcut |
| Algebraic remainder-sum elision (`sum (i+1)*r = sum (i+1)*x - d * sum (i+1)*q`) | `claude-r2`, `synthesis` | **Rule Z-6:** skips computing per-element remainders via problem-specific identity |
| Eager speculative evaluation of all dispatch arms via `cmov` | Initial `general/entry.c` hypothesis | **Empirically falsified** by `swap-branchy-dispatch-vs-general` (`1.02×–1.62×` slower on 21/21 `call-*` regions) |
| Floating-point FMA contraction or multi-lane FP sum reassociation | Evaluated in `search.zig` | **Illegal:** violates exact IEEE-754 bit parity |
| Unguarded vectorization over forward overlap / hoisting across stateful effects | Evaluated in `search.zig` | **Unsound:** silent memory/effect corruption |
