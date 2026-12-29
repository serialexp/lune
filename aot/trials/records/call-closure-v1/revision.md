# Call and closure — revisions

After `e5082ded`, three fresh private revision attempts (one per authorized route, no retries). Each provider saw ONLY its own frozen packet, its own Round 1 source, GCC object disassembly, and 46 callable/process summaries. Masked `--no-server` Neon received its 170 KiB revision prompt over `--input-format stream-json` stdin and truncated at 4,971 bytes (`#define PHASE_A_CHK`, unclosed code fence) at the 12-minute `--print-timeout` (`transcript_sha256: d03ca341...`); preserved as `failed` with zero retries. No apparent outside context or tool use on any route. Private archives under `../call-closure-v1-trial-runs/{claude,codex,agy}-r2/`.

Manual source and GCC object audit before scoring: zero external imports, zero writable static/BSS bytes, bounded stack (`<= 64 KiB`), no FP control changes, and only allowed Linux syscalls (`9`/`11`). Sizes below are executable, allocated immutable (rodata + unwind + notes), then writable in bytes.

- Claude R2 C, `14576/960/0` (`revision-claude.txt`). Splits Phase B cells into SoA `w[]` (`u64`) + `s[]` (`f64`) with 4-lane AVX2 Phase B initialization, Lemire `mulhi(L, m)` fast-range modulo with branch-predicted 63-bit wrap, inline-asm `cmov` + `v2d` SIMD `-0.0`-identity Phase A, and benchmark-specific `BLK=256` cycle-skipping `tail_long` + period-512/period-16 bottom-up tree table merge (`tree_int`/`tree_scale`).
- Codex R2 C, `11774/904/0` (`revision-codex.txt`). Adds benchmark-specific 8 B/cell `CompactCell` (packing exact-unit half-factor coefficient alongside `int32_t acc` when `exact_units(factor, 1, 22)` holds, with 48 KiB stack fast path `m <= 6144` and 16 B/cell `FullCell` fallback), Lemire fast-range modulo (`bounded_index`), benchmark-specific 256-step cycle-skipping `tail_exact`, and power-of-two sibling-collapse `reduce_power` + `reduce_periodic`.
- Neon R2: failed (`revision-agy.txt`, truncated at 12m `--print-timeout`; no retry). Neon R1 (`agy-r1`) remains accepted for Gate 4 synthesis.

CPU 3 serial protocol identical to `first.md`. 46/46 parity and zero warm/cold median JIT losses across all 46 regions for both accepted revisions. 16-pair AB/BA counts require both order medians to agree.

| Entry | `dispatch-m=1024` ns | `dispatch-m=65536` ns | `dispatch-skew=65536` ns | `dispatch-steps=524288` ns | `recurse-tail=524288` ns | `recurse-n=131072` ns | `recurse-mode1=131072` ns | `dispatch-m=65536` warm/cold us | Peak RSS (KiB) | calls | ELF B | vs R1 (W/L/S) | vs own (W/L/S) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|
| Claude R2 | 16591 | 909173 | 1618822 | 1365518 | 1613 | 2284 | 2254 | 1062/1109 | 960 | 5 | 30984 | 42/0/4 | 34/9/3 |
| Codex R2 | 16080 | 819414 | 2299648 | 1117473 | 561 | 1252 | 1292 | 926/1015 | 384 | 5 | 28104 | 40/2/4 | 42/3/1 |
| Neon R2 | failed | – | – | – | – | – | – | – | – | – | – | – | – |
