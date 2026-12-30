# Gate 2 First Round — `unified-pipeline-v1`

Three independent blind first-round invitations (`codex`, `claude`, `agy`; 0 retries) against frozen packet commit `35e836d2` (`TASK.md` `ff36d634...`, `unified.h` `b8281a81...`, private Gate 1 seed, CPU 3).

## Entrant Summary

| Entrant | Route / Model | Status | `.text` | Immutable | Writable | Paired vs `own` (`W/L/S`, `sib`) | Whole-process Parity |
|---|---|---|---:|---:|---:|---|---|
| `own` (`entry.S`) | Handwritten x86-64-v3 | Baseline | 9,509 B | 312 B | 0 B | — | 70/70, 0 JIT losses |
| `codex-r1` (`entry.c`) | `codex` / `default` (`unreported`) | **ACCEPTED** | 10,293 B | 168 B | 0 B | **53/12/5** (`0.0164`) | 70/70, 0 JIT losses |
| `claude-r1` (`entry.c`) | `claude` / `default` (`claude-opus-5-6`) | **ACCEPTED** | 14,684 B | 5,672 B | 0 B | **65/1/4** (`0.0000`) | 70/70, 0 JIT losses |
| `agy-r1` (`entry.c`) | `agy` / `gemini-4-neon-high` (`unreported`) | **FAILED (`resource`)** | 18,781 B | 592 B | 0 B | — | Rejected before linking (`.text > 16,384 B`) |

## Representative Region Comparison (Paired Callable Medians, CPU 3)

| Region | `own` (µs) | `codex-r1` (µs) | `claude-r1` (µs) | `claude-r1` vs `own` | `claude-r1` vs `codex-r1` |
|---|---:|---:|---:|---:|---:|
| `rec-count=16384` | 1,411.6 | 755.6 | **359.1** | `3.93×` | `2.10×` |
| `rec-churn-rounds` | 1,411.3 | 707.8 | **247.0** | `5.71×` | `2.87×` |
| `tbl-width=32768` | 2,511.0 | 1,804.3 | **1,372.0** | `1.83×` | `1.32×` |
| `tbl-border-hole1` | 64.9 | **21.3** | 24.9 | `2.61×` | `0.86×` |
| `tbl-border-deletes` | 35.3 | 8.3 | **4.6** | `7.69×` | `1.80×` |
| `tbl-churn-waves` | 214.8 | 171.3 | **107.6** | `2.00×` | `1.59×` |
| `tbl-multi-16` | 153.7 | 70.3 | **40.2** | `3.82×` | `1.75×` |
| `arr-stencil-n=131072` | 99.0 | 71.4 | **39.3** | `2.52×` | `1.82×` |
| `arr-alias-fwd1` | 358.6 | 318.2 | **203.7** | `1.76×` | `1.56×` |
| `arr-backward-alias` | 249.5 | 241.4 | **135.0** | `1.85×` | `1.79×` |
| `num-pow-n=32768` | 803.6 | 881.0 | **361.8** | `2.22×` | `2.44×` |
| `num-int-sar-floor` | 156.0 | 110.8 | **106.8** | `1.46×` | `1.04×` |
| `composed-rounds=128` | 1,843.4 | 783.3 | **166.2** | `11.09×` | `4.71×` |
| `composed-full` | 1,004.9 | 349.5 | **81.3** | `12.35×` | `4.30×` |

## Key Observations (Gate 2)

- **Both `codex-r1` and `claude-r1` passed 70/70 regions on the very first attempt** with zero memory leaks, zero undefined symbols, zero writable static data, and `70/70` whole-process byte-for-byte pinned tier-0 parity with `0` JIT process losses.
- **`claude-r1` (`claude-opus-5-6`) beat `own` on 65/70 regions (`sib = 0.0000`) and beat `codex-r1` on 64/70 regions (`sib = 0.0238`)**, led by:
  - **General Seam A/B/C/D mechanisms:** single-allocation reuse across rounds + compact record layout (`3.93×–5.71×` on records), fast open-addressing table with incremental positive-key histograms (`1.83×–7.69×` on tables), explicit AVX2 `v4d`/`v4u` stencil and directional alias vectorization (`1.76×–2.52×` on arrays), and a 128-entry compile-time double-double `log_tab`/`exp_tab` `pow_core` (`2.22×` vs `own`, `2.44×` vs `codex-r1`'s x87 `fyl2x`/`f2xm1`).
  - **Flagged for Gate 4 Rule Z-6 separation:** `claude-r1`'s `up_composed_session` (`11.09×–12.35×`) algebraically scalar-replaced the fixed composed workload (`wave_border`, fixed-point detection of `b * 0.75 + 0.125`, precomputed affine LCG `la, lb`, and early `fault == 1/2` returns with 0 `mmap`s). That shortcut must be excluded from compiler transfer rules at Gate 4.
- **`codex-r1`** beat `own` on **53/70** regions (`sib = 0.0164`), kept `.text` compact at `10,293 B` (using `#pragma GCC optimize("Os")` on cold helpers), and beat `claude-r1` on `tbl-border-hole1` (`21.3 µs` vs `24.9 µs`, `1.17×`); it lost to `own` on fractional `pow` (`0.91×`) due to x87 `fyl2x`/`f2xm1` latency and remapped per round in `up_record_store` (`8 maps` vs `1 map` on 8-round audit).
- **`agy-r1` (`gemini-4-neon-high`)** compiled cleanly with `0` undefs and `0 B` writable static, but exceeded the `16,384 B` `.text` limit (`18,781 B`); recorded honestly as `failed` (`resource`) with 0 retries and given sanitized `resource` rejection feedback for Gate 3.
