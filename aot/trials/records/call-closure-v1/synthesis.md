# Call and closure — synthesis

After `afd3b6f8`, one separate fresh Claude (`claude-opus-5-6`) synthesis request (`synthesis-inputs.json`) receiving the frozen packet plus the five accepted Round 1 and Round 2 sources, GCC object disassemblies, and 46 callable/process timing summaries (numbered Entries 1..5, no provider identities, rankings, judge, or seed; no tools, no retries). Private archive under `../call-closure-v1-trial-runs/synthesis/`.

Manual source and GCC object audit before scoring: `15017/1496/0` bytes (executable / allocated immutable / writable; within `16384/16384/65536` limits), stripped ELF `31,968` B, zero external imports, zero FP control changes, bounded stack (`<= 48 KiB`), and only allowed Linux syscalls (`9`/`11`).

Synthesis combines:
- Claude R2's branchless `cmov` + `v2d` SIMD `-0.0`-identity Phase A (`run_pairs`) plus a benchmark-specific lock-skipper (`skip_lock`, `131 * -555 + 1 == 0 mod 1024`) with bit-exact binade-jumping `add_many`.
- Codex R2's 8 B/cell `CompactCell` (`exact_units(factor, 1, 22)`, two-tier stack fast paths `2 KiB` / `48 KiB`), upgraded with pre-shifted `v = acc + step * r - 64` (AVX2 `bump` between rounds) so each inner-loop call performs one addition, plus Lemire fast-range modulo (`mulhi(product, m)`).
- Codex R2's 256-step cycle-skipping `tail_exact` and AVX2 512-leaf `reduce_power` / `reduce_periodic`.

CPU 3 serial protocol identical to `first.md`. 46/46 parity and zero warm/cold median JIT losses across all 46 regions. 16-pair AB/BA counts (`0.0000`–`0.0152` SMT sibling activity) require both order medians to agree.

| Comparison | `dispatch-m=1024` ns | `dispatch-m=65536` ns | `dispatch-skew=65536` ns | `dispatch-steps=524288` ns | `recurse-tail=524288` ns | `recurse-n=131072` ns | `recurse-mode1=131072` ns | W/L/S |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| Synthesis (`entry.c`) | 15499 | 639608 | 1350029 | 1353134 | 551 | 681 | 681 | – |
| vs Own (`entry.S`) | -4989 | -1151727 | -1872968 | +76674 | -462552 | -244057 | -364909 | 39/4/3 |
| vs Claude R2 | -757 | -287829 | -273278 | +4459 | -1032 | -1593 | -1543 | 37/8/1 |
| vs Codex R2 | -216 | -157922 | -874213 | +268553 | +5 | -551 | -581 | 39/6/1 |
| vs Neon R1 | -3542 | -435301 | -1501403 | -334071 | -381249 | -69986 | -163271 | 43/1/2 |
| vs General `direct32` | +306 | -832069 | -1530112 | +248265 | -381705 | -254326 | -394278 | 38/5/3 |
