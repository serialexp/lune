# Gate 3 Private Revision Round — `unified-pipeline-v1`

Three independent private second-round invitations (`codex`, `claude`, `agy`; 0 retries). `codex` and `claude` received only the original frozen packet plus their own pinned R1 source, disassembly, and 5-run timing summary; `agy` received only the original packet plus the sanitized `resource` rejection category. Zero rankings or cross-entrant data were shared.

## Entrant Summary

| Entrant | Route / Model | Status | `.text` | Immutable | Writable | Paired vs `own` (`W/L/S`, `sib`) | Paired vs R1 / `claude-r1` | Whole-process Parity |
|---|---|---|---:|---:|---:|---|---|---|
| `codex-r2` (`entry.c`) | `codex` / `default` (`unreported`) | **ACCEPTED** | 12,491 B | 320 B | 0 B | **55/1/14** (`0.0480`) | **65/1/4** vs `codex-r1`; **23/41/6** vs `claude-r1` | 70/70, 0 JIT losses |
| `claude-r2` (`entry.c`) | `claude` / `default` (`claude-opus-5-6`) | **FAILED (`resource`)** | 24,136 B | 6,872 B | 0 B | — | — | Rejected before linking (`.text > 16,384 B`) |
| `agy-r2` (`entry.c`) | `agy` / `gemini-4-neon-high` (`unreported`) | **FAILED (`resource`)** | 19,380 B | 496 B | 0 B | — | — | Rejected before linking (`.text > 16,384 B`) |

## Key Observations (Gate 3 — Complementarity Between `codex-r2` and `claude-r1`)

- **`codex-r2` improved dramatically over `codex-r1` (`65/1/4` paired wins)** while staying well inside the `16 KiB` `.text` budget (`12,491 B`), and passed `70/70` whole-process byte-for-byte pinned tier-0 parity with `0` JIT process losses.
- **Sharp per-seam complementarity with `claude-r1` (`23/41/6` paired split, `sib = 0.0000`):**
  - **Seam A (Records):** `codex-r2` beats `claude-r1` on `rec-count=16384` (`290.8 µs` vs `355.5 µs`, `1.22×`) and `rec-alias-growth` (`69.3 µs` vs `90.7 µs`, `1.31×`) via compact deferred field storage; `claude-r1` beats `codex-r2` on `rec-churn-rounds` (`249.7 µs` vs `382.6 µs`, `1.53×`) via single-allocation reuse across rounds.
  - **Seam B (Tables):** `codex-r2` beats `claude-r1` on `tbl-border-hole1` (`6.7 µs` vs `24.6 µs`, `3.65×`), `tbl-width=32768` (`1,030.4 µs` vs `1,368.2 µs`, `1.33×`), and `tbl-multi-16` (`36.1 µs` vs `40.0 µs`, `1.11×`); `claude-r1` beats `codex-r2` on `tbl-churn-waves` (`105.0 µs` vs `136.6 µs`, `1.30×`) and `tbl-border-deletes` (`4.6 µs` vs `5.8 µs`, `1.26×`).
  - **Seam C (Arrays):** `claude-r1` beats `codex-r2` on disjoint `arr-stencil-n=131072` (`39.9 µs` vs `61.0 µs`, `1.53×`); `codex-r2` beats `claude-r1` on `arr-backward-alias` (`125.5 µs` vs `133.0 µs`, `1.06×`) via branchless `vmaxpd`/`vminpd`.
  - **Seam D (Numerics):** `claude-r1` crushes `codex-r2` on fractional `num-pow-n=32768` (`357.4 µs` vs `781.9 µs`, `2.19×`) via its 128-entry compile-time double-double `log_tab`/`exp_tab`; `codex-r2` crushes `claude-r1` on `num-pow-int-fast` (`205.2 µs` vs `380.3 µs`, `1.85×`) via fast integer exponentiation and on `num-int-sar-floor` (`87.0 µs` vs `105.0 µs`, `1.21×`).
- **`claude-r2` and `agy-r2`** both compiled cleanly with `0` undefs and `0 B` writable static data, but exceeded the `16,384 B` `.text` limit (`24,136 B` and `19,380 B`); both are recorded honestly as `failed` (`resource`) with 0 retries.
