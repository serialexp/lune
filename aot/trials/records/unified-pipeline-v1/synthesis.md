# unified-pipeline-v1 — Gate 4 Synthesis Record

## Separate Synthesis Run (Claude `claude-opus-5-6`)

- **UTC:** `2026-12-30T06:09:48Z` (strictly after Gate 3 `revision-rows.tsv` latest `2026-12-30T05:56:24Z`).
- **Provider / Model:** `claude` / `default` (`claude-opus-5-6`).
- **Inputs supplied (`synthesis-inputs.json`):** Frozen public packet (`TASK.md` `ff36d634...`, `unified.h` `b8281a81...`) + all 3 accepted R1/R2 entries (`codex-r1`, `claude-r1`, `codex-r2`) with their paired 5x timing summaries, public source texts, and disassemblies (zero holdout or private compiler info).
- **Extracted submission (`synthesis.txt`):** `entry.c` (`48,304 B`, SHA-256 `7f23880fa0d128dcc2176e38a6f7f244e1a18e1b85e0a1d4e85a35588132437f`; `synthesis.txt` SHA-256 `c780d291176a203e0648df3845cca62d97af84ac247a069f0e5759f490b908d3`).
- **Outcome:** **REJECTED BEFORE LINKING (`object budget`) — 0 retries.**
  - Compiled cleanly under the packet's exact freestanding GCC 13.3.0 `-O3 -std=gnu17 -march=x86-64-v3 -ffp-contract=off` flags with **0 undefined symbols**, **0 B writable static** (`.data = 0`, `.bss = 0`), and **6,128 B `.rodata*`** (`7,072 B` total non-code alloc including `.eh_frame`/notes `<= 16,384 B`), but **`.text = 0x4577` (17,783 B) + `.text.unlikely = 0x16` (22 B) = `17,805 B > 16,384 B`** (`+1,421 B` over the hard 16 KiB `.text` budget).
  - Per `aot-native-trial` request-cap rules, **0 retries** were performed (`7/7` paid requests spent: 3 R1 + 3 R2 + 1 synthesis; 0 Grok).
  - Verbatim extracted `entry.c` is preserved in `synthesis.txt` (matching `aot/trials/record.mah` schema) while this note and `bounds.md` record its pre-link budget rejection honestly.

## Complete Entrant Ledger (`own`, Gate 2 R1, Gate 3 R2, Gate 4 Synthesis & General Witness)

| Entrant | Provider / Model | Status | `.text` (B) | `.rodata*` (B) | Writable (B) | Parity (70 regions) | JIT Process Losses | Paired W/L/S vs `own` (`sib`) |
|---|---|---|---:|---:|---:|---:|---:|---|
| `own` | Handwritten x86-64-v3 `entry.S` | Reference | 9,509 | 312 | 0 | 70/70 | 0 | baseline |
| `codex-r1` | `codex` / `default` (`unreported`) | **ACCEPTED** | 10,293 | 168 | 0 | 70/70 | 0 | `53/12/5` (`0.0164`) |
| `claude-r1` | `claude` / `claude-opus-5-6` | **ACCEPTED** | 14,684 | 5,672 | 0 | 70/70 | 0 | `65/1/4` (`0.0000`) |
| `agy-r1` | `agy` / `gemini-4-neon-high` | FAILED (`resource`) | 18,781 | 592 | 0 | n/a | n/a | rejected > 16 KiB (0 retries) |
| `codex-r2` | `codex` / `default` (`unreported`) | **ACCEPTED** | 12,491 | 320 | 0 | 70/70 | 0 | `55/1/14` (`0.0480`) |
| `claude-r2` | `claude` / `claude-opus-5-6` | FAILED (`resource`) | 24,136 | 6,872 | 0 | n/a | n/a | rejected > 16 KiB (0 retries) |
| `agy-r2` | `agy` / `gemini-4-neon-high` | FAILED (`resource`) | 19,380 | 496 | 0 | n/a | n/a | rejected > 16 KiB (0 retries) |
| `synthesis` | `claude` / `claude-opus-5-6` | FAILED (`budget`) | 17,805 | 6,128 | 0 | n/a | n/a | rejected > 16 KiB (0 retries) |
| `general` | Controlled 100%-general witness | **CONTROL PASS** | 13,574 | 5,704 | 0 | 70/70 | 0 | `64/3/3` (`0.0164`) |

## Architectural Analysis of R1/R2/Synthesis Entrants (Rule Z-6 Separation)

Manual source audit of `codex-r1`, `claude-r1`, `codex-r2`, and `synthesis/entry.c` cleanly separated **8 general compiler-transferable mechanisms** from **contract-specific shortcuts** (which also accounted for `+4.3 KiB` of `.text` bloat in `synthesis/entry.c` — `object_batch` 1,451 B + `wave_border` 378 B + `stencil_sums` 526 B + `up_composed_session` 1,959 B):

1. **100%-General mechanisms carried cleanly across entrants (ADMITTED & verified via controlled swaps G1–G8):**
   - **Seam A (Records & Lifetimes):** Stack-first flat slab with single-`mmap` cross-round reuse (`claude-r1`), packed 16-bit presence bitmask (`u16 msk[cap]`) with AVX2 4-wide initialization, and guarded small-set inline handler dispatch (no indirect function-pointer table).
   - **Seam B (Owned Dynamic Sparse Tables):** Owned 24-byte `Ent` slots with stack-first storage, backward-shift deletion (`map_erase`, zero tombstones, flat RSS under churn waves, `claude-r1`), combined with `codex-r2`'s incremental `O(1)` positive-key power-of-two bin histogram (`BorderInfo.bin[19]`) + dirty-bit border cache.
   - **Seam C (Directional-Safe Strict IEEE-754 Stencils):** Alias-guarded 4-wide non-FMA AVX2 stencil + exact IEEE-754 `vmaxpd`/`vminpd` NaN- and `-0.0`-preserving clamp/abs-diff (`codex-r2`), strict ordered left-to-right `vaddsd` fold, exact scalar fallback on forward/backward overlap `0 < |dst - src| < 32`, and 4-wide AVX2 SIMD digest.
   - **Seam D (Exact Numerics):** 128-entry compile-time double-double `log_tab`/`exp_tab` `pow_core` (`5.1 KiB` `.rodata`, `claude-r1`) + exact `integer_power` fast path (`codex-r2`: power-of-two exponent scaling + exact double/extended binary exponentiation + `vsqrtsd` for `±0.5`) + branchless single-range `floor`/`ceil` (`fits = (x >= -2^63) & (x < 2^63)`), branchless `sar64`, and branchless Lua 5.4 float-limit `for_prep` trip-count (`synthesis`).
2. **Contract/fixture-specific shortcuts present in R1/R2/synthesis (REJECTED under Rule Z-6):**
   - Lazy op-stream recomputation (`initial_field` in `codex-r2`/`synthesis`) relying on the synthetic `UP_REC_CREATE` formula instead of owning record fields.
   - 8-byte op-stream index slots (`stored_key(ops, slot)` in `codex-r2`/`synthesis`) referencing the immutable `UpTblOp` input array instead of owning table keys and values.
   - Multi-pass idempotency collapse (`passes = 1` in `claude-r1`/`codex-r2`/`synthesis`) on disjoint/pure stencils.
   - Closed-form algebraic replacement of `up_composed_session` (`wave_border`, `object_step`/`object_batch`, fixed-point `t == b` break, `pw[32]` hoist across rounds, composed `la`/`lb` LCG recursion, and early `fault == 1/2` returns with 0 allocations — which also broke `audit.mah` `ENOMEM` and error-path mapping checks).

See `bounds.md`, `swaps.tsv`, and `decision.md` for the exact Zig proofs (`aot/bounds/unified-pipeline-v1/search.zig`), controlled single-axis swap measurements, and final Gate 5A compiler rules for `docs/design/94-unified-aot-pipeline.md`.
