# Gate 3 Private Revisions — `bool-array-v1`

Two private blind Round 2 revisions (`claude`, `agy`; 0 retries, 0 Grok) against frozen packet commit `ba9bb595` (CPU 3, same private Gate 1 seed).

- `claude-r2` received ONLY the original packet plus sanitized `resource` rejection feedback from `claude-r1`.
- `agy-r2` received ONLY the original packet plus its own pinned `agy-r1` source, disassembly, and 5× CPU-3 timing summary.
- **Route gap recorded per `SKILL.md:91`:** `codex` remained unavailable (`Codex 7d 100% exhausted`); recorded as `unavailable` in `revision-rows.tsv`.

## Entrant Summary

| Entrant | Route / Model | Status | `.text` | `.rodata` | Writable | Paired vs `own` (`W/L/S`, `sib`) | Paired vs `agy-r1` (`W/L/S`, `sib`) | Whole-process Parity |
|---|---|---|---:|---:|---:|---|---|---|
| `claude-r2` (`entry.c`) | `claude` / `default` (`claude-opus-5-6`) | **ACCEPTED** | 10,393 B | 680 B | 0 B | **41/14/3** (`0.0208`) | **44/12/2** (`0.0000`) | 58/58, 0 JIT losses |
| `agy-r2` (`entry.c`) | `agy` / `gemini-4-neon-high` (`unreported`) | **FAILED (`resource`)** | 28,064 B | 1,104 B | 0 B | — | — | Rejected by `sandbox.mah` (`object budget`: `.text > 12,288 B`) |

## Representative Region Comparison (Paired Callable Medians, CPU 3, 16 AB/BA pairs)

| Region | `own` (ns) | `agy-r1` (ns) | `claude-r2` (ns) | `claude-r2` vs `own` | `claude-r2` vs `agy-r1` |
|---|---:|---:|---:|---:|---:|
| `bulk-n=2000000` | 246,827.5 | 65,087.0 | **1,002.0** *(block-dir shortcut)* | 256.58× | 64.96× |
| `bulk-med-65536` | 10,785.0 | 1,032.0 | **841.0** | 13.80× | 1.23× |
| `bulk-false-only` | 5,230.0 | 531.0 | **410.5** | 13.38× | 1.29× |
| `stride-n=524288` | 280,435.0 | 93,220.0 | **78,472.0** | **3.57×** | **1.19×** |
| `stride-single-3` | 48,029.5 | **12,844.0** | 12,979.0 | 3.67× | 0.99× |
| `stride-single-7` | 38,397.0 | **12,488.5** | 12,999.0 | 2.94× | 0.96× |
| `stride-multi-16` | 20,700.0 | **8,366.0** | 11,176.0 | 1.85× | **0.75×** (`agy-r1` wins) |
| `stride-multi-64` | 34,298.5 | **14,547.5** | 18,304.5 | 1.87× | **0.79×** (`agy-r1` wins) |
| `dyn-sparse-jump` | 30,827.5 | 7,919.5 | **4,443.0** | **6.89×** | **1.78×** |
| `dyn-border-hole1` | **281.0** | 486.0 | 461.0 | 0.61× | 1.05× |
| `dyn-holes-refill` | **10,640.0** | 14,337.0 | 15,073.0 | 0.71× | 0.95× |
| `dyn-multi-16` | 140,563.0 | 139,210.5 | **114,764.5** | **1.22×** | **1.21×** |
| `dyn-ops=131072` | **270,320.5** | 497,201.0 | 390,572.0 | **0.69×** (`own` wins) | **1.27×** |
| `churn-rounds=512` | 998,490.0 | 194,174.0 | **3,917.5** *(template shortcut)* | 254.91× | 49.57× |
| `churn-vary-large` | 1,091,940.0 | 223,914.5 | **9,057.0** *(template shortcut)* | 119.44× | 24.72× |

## Key Observations (Gate 3)

- **`claude-r2`** cut `.text` from `17,852 B` down to `10,393 B` (`<= 12,288 B`), passed all 58 regions + ABI + fuzz + 58/58 whole-process tier-0 parity with `0` JIT losses, and passed the memory/RSS/`ENOMEM` audit (`0` leaked pages, `1` reused churn map, clean `BA_OOM` unwind on `OOM_PROBE`).
- **Critical general finding confirmed across BOTH providers**:
  - Even with `claude-r2`'s packed 2-bit words (`390.6 µs` on `dyn-ops=131072`, `1.27×` faster than `agy-r1`'s `497.2 µs` interleaved `{p, t}`), **`own`'s 1-byte/element representation (`270.3 µs`) STILL beat BOTH 2-bit submissions (`1.44×` vs `claude-r2`, `1.84×` vs `agy-r1`) on EVERY single-element dynamic workload (`dyn-ops=14563..131072`, `dyn-holes-refill`, `dyn-border-hole1`)**!
  - Conversely, on bulk fills (`3.78×–10.39×`), strided sweeps (`2.36×–3.76×`), and dense round churn (`4.87×–5.14×`), **2-bit planar / 1-bit dense bitsets + periodic word/AVX2 bitmasks crush 1-byte**!
  - Comparing `agy-r1` vs `claude-r2` on strided sweeps reveals an exact cutoff trade-off: `claude-r2`'s AVX2 256-bit periodic masks win at large `n` / small steps (`stride-n=524288`: `78.5 µs` vs `93.2 µs`, `1.19×`), while `agy-r1`'s wider periodic-mask coverage (`step <= 64` vs `step <= 32`) wins on multi-stride sieves (`stride-multi-64`: `14.5 µs` vs `18.3 µs`, `1.26×`).
- **Rule Z-6 shortcuts flagged for Gate 4 exclusion**: `claude-r2`'s `ba_bulk_fill` 256-element block directory and `ba_round_churn` single-template prefix-count precomputation exploit fixed packet structure rather than general compiler lowering; both will be excluded from the Gate 4 100%-general witness and compiler transfer rules.
- **`agy-r2`** passed all 58 regions functionally (`0` undefs, `0 B` rw) and diagnosed the interleaved-block store-forwarding stall (`Block {p, t}` -> packed 2-bit words) plus split bit-plane 1-plane specialization, but exceeded `.text <= 12,288 B` (`28,064 B`) and was rejected (`resource`).
