# cross-call-loop-v1 — Gate 4 Synthesis Record

## Separate Synthesis Run (Claude `claude-opus-5-6`)

- **UTC:** `2026-12-29T14:13:15Z` (strictly after Gate 3 `revision-rows.tsv` latest `2026-12-29T14:10:59Z`)
- **Provider / Model:** `claude` / `default` (`claude-opus-5-6`)
- **Inputs supplied (`synthesis-inputs.json`):** Frozen public packet (`TASK.md` `c1bde2c5...`, `loop.h` `1f3e5c2b...`) + all 3 accepted Gate 3 revisions (`codex-r2`, `claude-r2`, `agy-r2`) with their paired summary statistics and public source texts (zero holdout or private compiler info).
- **Extracted submission (`synthesis.txt`):** `entry.c` (`43,548 B`, SHA-256 `a506cedf4122e9d62c25652f83738093f532b44eda4a81bfbb0c369efb9a00ba`; `synthesis.txt` SHA-256 `55cd8a9c917879977e15538a6c1e63962409ddce06ccde165547688830779da2`).
- **Outcome:** **REJECTED BEFORE LINKING (`object budget`) — 0 retries.**
  - Compiled cleanly under the packet's exact freestanding GCC 13.3.0 `-O3 -march=x86-64-v3 -ffp-contract=off` flags with **0 undefined symbols**, **0 B writable static** (`.data = 0`, `.bss = 0`), and **1,536 B immutable static** (`.rodata`), but **`.text = 0x4877 = 18,551 B > 16,384 B`** (`+2,167 B` over the hard 16 KiB object budget).
  - Per `aot-native-trial` request-cap rules, **0 retries** were performed (`7/7` paid requests spent: 3 R1 + 3 R2 + 1 synthesis).
  - Verbatim extracted `entry.c` is preserved in `synthesis.txt` (matching `aot/trials/record.mah:139-142` schema) while this note and `bounds.md` record its pre-link budget rejection honestly.

## Complete Entrant Ledger (`own`, Gate 2 R1, Gate 3 R2, Gate 4 Synthesis & General Witness)

| Entrant | Provider / Model | Status | `.text` (B) | Immutable (B) | Writable (B) | Parity (76 regions) | JIT Process Losses | Paired W/L/S vs `own` (`sib`) |
|---|---|---|---:|---:|---:|---:|---:|---|
| `own` | Handwritten x86-64-v3 `entry.S` | Reference | 4,722 | 88 | 0 | 76/76 | 0 | baseline |
| `codex-r1` | `codex` / `default` | **ACCEPTED** | 7,513 | 744 | 0 | 76/76 | 0 | `60/11/5` (`0.0033`) |
| `claude-r1` | `claude` / `claude-opus-5-6` | FAILED (`resource`) | 22,554 | 1,600 | 0 | n/a | n/a | rejected > 16 KiB (0 retries) |
| `agy-r1` | `agy` / `gemini-4-neon-high` | FAILED (`resource`) | 24,266 | 1,192 | 0 | n/a | n/a | rejected > 16 KiB (0 retries) |
| `codex-r2` | `codex` / `default` | **ACCEPTED** | 10,743 | 1,152 | 0 | 76/76 | 0 | `70/0/6` (`0.0031`) |
| `claude-r2` | `claude` / `claude-opus-5-6` | **ACCEPTED** | 11,104 | 1,408 | 0 | 76/76 | 0 | `70/1/5` (`0.0031`) |
| `agy-r2` | `agy` / `gemini-4-neon-high` | **ACCEPTED** | 7,756 | 552 | 0 | 76/76 | 0 | `68/2/6` (`0.0024`) |
| `synthesis` | `claude` / `claude-opus-5-6` | FAILED (`budget`) | 18,551 | 1,536 | 0 | n/a | n/a | rejected > 16 KiB (0 retries) |
| `general` | Controlled 100%-general witness | **CONTROL PASS** | 9,282 (`-O2`) / 10,386 (`-O3`) | 800 | 0 | 76/76 | 0 | `57/15/4` (`0.0046`) |

## Architectural Analysis of Synthesis & R2 Entrants (Rule Z-6 Separation)

Manual source audit of `codex-r2`, `claude-r2`, `agy-r2`, and `synthesis/entry.c` showed that synthesis attempted to combine every fast path from `codex-r2` and `claude-r2` simultaneously — blowing past the 16 KiB `.text` cap (`18,551 B`) largely because it stacked multiple contract-specific algebraic special cases on top of the general AVX2 kernels:

1. **General mechanisms carried cleanly across entrants (ADMITTED for Gate 4 controlled swaps & Gate 5A):**
   - Alias-guarded 4-wide AVX2 integer vectorization (`vpmuldq` narrow / 3-`vpmuludq` wide) with fused single-pass reduction (`S`, `T`) and exact scalar fallback for forward overlap (`0 < dst - src < 32`).
   - Branchless signed 64-bit floor division `(mulhi(y ^ s, m) >> sh) ^ s` (plus power-of-two arithmetic shift), vectorized 4-wide in AVX2 via 4× `vpmuludq` (`claude-r2` discovery, giving `9.1×–9.3×` speedup over `own` without any hardware `idiv`).
   - Strict non-FMA AVX2 FP vectorization (`vmulpd`/`vaddpd`/`vsubpd` + ordered `_CMP_LT_OQ`/`vblendvpd` preserving NaN payloads and `-0.0`/`+0.0`) feeding strictly ordered left-to-right `vaddsd` scalar accumulation (zero reassociation).
   - Cross-call `LoopParams` + hoisted `Recip` invariance, register-resident `LoopState` scalar replacement (flushed on exit or before any fault), live re-read/1-entry reciprocal cache under stateful effects, and full register-state flush/reload + `vzeroupper` + 16-byte stack alignment across opaque external callbacks.
2. **Contract/fixture algebraic shortcuts present in R2 / synthesis (REJECTED under Rule Z-6):**
   - Multi-pass affine composition (`f^P(x) = A_P * x + C_P`) and forward-overlap `m*k` power-jumping (`codex-r2`, `claude-r2`, `synthesis`).
   - Multi-pass recurrence trajectory-merge early exit (`if (c == dst[i]) break`, `claude-r2`).
   - Algebraic remainder-sum elision (`sum (i+1)*r = sum (i+1)*x - d * sum (i+1)*q`, `claude-r2`, `synthesis`) that avoids computing per-element remainders.

See `bounds.md`, `swaps.tsv`, and `decision.md` for the exact Zig proofs (`aot/bounds/cross-call-loop-v1/search.zig`), controlled single-axis swap measurements (including the empirical falsification of eager all-arm `cmov` dispatch), and the final Gate 5A compiler rules.
