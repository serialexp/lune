# Gate 2 First Round — `bool-array-v1`

Two independent blind first-round invitations (`claude`, `agy`; 0 retries, 0 Grok) against frozen packet commit `ba9bb595` (`TASK.md` `1989049f...`, `bool_arr.h` `a147c1d1...`, private Gate 1 seed, CPU 3).

**Route gap recorded per `SKILL.md:91`:** `codex` was unavailable (`Codex 7d 100% exhausted` for 6+ days); not invoked and recorded as `unavailable` in `first-rows.tsv`.

## Entrant Summary

| Entrant | Route / Model | Status | `.text` | `.rodata` | Writable | Paired vs `own` (`W/L/S`, `sib`) | Whole-process Parity |
|---|---|---|---:|---:|---:|---|---|
| `own` (`entry.S`) | Handwritten x86-64-v3 | Baseline | 4,590 B | 0 B | 0 B | — | 58/58, 0 JIT losses (`9.77×–35.88×` warm) |
| `claude-r1` (`entry.c`) | `claude` / `default` (`claude-opus-5-6`) | **FAILED (`resource`)** | 17,852 B | 800 B | 0 B | — | Rejected by `sandbox.mah` (`object budget`: `.text > 12,288 B`) |
| `agy-r1` (`entry.c`) | `agy` / `gemini-4-neon-high` (`unreported`) | **ACCEPTED** | 9,152 B | 696 B | 0 B | **41/12/5** (`0.0000`) | 58/58, 0 JIT losses |

## Representative Region Comparison (Paired Callable Medians, CPU 3, 16 AB/BA pairs)

| Region | `own` (ns) | `agy-r1` (ns) | `agy-r1` vs `own` | Faster pairs |
|---|---:|---:|---:|---:|
| `bulk-n=2000000` | 246,516.5 | **65,242.5** | **3.78×** | 16/16 |
| `bulk-med-65536` | 10,725.0 | **1,032.0** | **10.39×** | 16/16 |
| `bulk-false-only` | 5,119.5 | **531.0** | **9.64×** | 16/16 |
| `stride-n=524288` | 280,315.5 | **93,180.0** | **3.01×** | 16/16 |
| `stride-single-3` | 47,965.0 | **12,754.0** | **3.76×** | 16/16 |
| `stride-single-7` | 38,276.5 | **12,488.5** | **3.06×** | 16/16 |
| `stride-multi-64` | 34,355.0 | **14,538.0** | **2.36×** | 16/16 |
| `dyn-sparse-jump` | 30,397.0 | **7,900.0** | **3.85×** | 16/16 |
| `dyn-border-hole1` | **285.5** | 486.0 | 0.59× | 0/16 |
| `dyn-holes-refill` | **10,775.0** | 14,326.5 | 0.75× | 0/16 |
| `dyn-ops=131072` | **271,323.5** | 499,250.0 | 0.54× | 0/16 |
| `churn-rounds=512` | 998,259.5 | **194,279.0** | **5.14×** | 16/16 |
| `churn-vary-large` | 1,091,154.0 | **223,819.0** | **4.88×** | 16/16 |
| `churn-suffix-holes` | 542,411.0 | **111,308.5** | **4.87×** | 16/16 |

## Key Observations (Gate 2)

- **Both blind providers independently converged on 2-bit planar (`present` + `true` bitmasks) representation**, cutting memory footprint by `4×` vs 1-byte (`own`) and fitting up to `65,536` elements in a 16 KiB stack buffer with zero syscalls.
- **`agy-r1` (`gemini-4-neon-high`)** passed all 58 regions + ABI/fuzz checks + 58/58 whole-process tier-0 parity with `0` JIT losses and `.text = 9,152 B <= 12,288 B`. High-size `audit.mah` (`idx=500000` for Seam C, `max_n=262144` for Seam D, since `20000`/`65536` fit on `agy-r1`'s 2-bit/1-bit stack with 0 `mmap`s!) passed all 11 memory/RSS/`ENOMEM` modes cleanly (`peak 32 KiB` vs `128 KiB` for `own`).
- **Clear physical split (`W/L/S = 41/12/5`, `sib = 0.0000`)**:
  - `agy-r1` crushed `own` on bulk fills (`3.78×–10.39×`), strided sweeps via 64-bit periodic bitmasks (`2.36×–3.76×`), sparse dynamic jump (`3.85×`), and 1-bit dense churn (`4.87×–5.14×`).
  - `own` (1-byte/elem) beat `agy-r1` (2-bit planar) on ALL random/sequential scalar `ba_dynamic_ops` regions (`1.33×–1.84×` faster than `agy-r1` on `dyn-ops=14563..131072`, `dyn-holes-refill`, and `dyn-border-hole1`), because scalar RMW bit-manipulation + bucket updates cost more per op than a single byte store/load!
- **`claude-r1` (`claude-opus-5-6`)** passed all 58 regions functionally with zero undefined symbols and `0 B` writable static, but exceeded the `12,288 B` `.text` budget (`17,852 B`), so `sandbox.mah` rejected it (`object budget`); recorded honestly as `failed` (`resource`) with sanitized `resource` feedback for Gate 3 R2. (Also noted `claude-r1`'s `ba_round_churn` precomputes a single invariant stride pattern + prefix counts across rounds, which will be filtered under Rule Z-6 if it reappears.)
