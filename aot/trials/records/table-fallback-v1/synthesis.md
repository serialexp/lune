# Table fallback v1 — synthesis

After `f268276b`, one separate fresh Claude (`claude-opus-5-6`) synthesis request (`synthesis-inputs.json`) receiving the frozen packet (`TASK.md` `116d86e5`, `table.h` `6b9add20`) plus the five accepted Round 1 and Round 2 sources, GCC object disassemblies, and 83 callable timing summaries (numbered Entries 1..5, no provider identities, rankings, judge, or seed; no tools, no retries). Private archive under `../table-fallback-v1-trial-runs/synthesis/`.

Manual source and GCC object audit before scoring: `8566/760/0` bytes (executable / allocated immutable / writable; within `16384/16384/0` limits), stripped ELF `10,768` B, zero external imports, zero FP control changes, bounded stack (`<= 32 KiB`), and only allowed Linux syscalls (`9`/`11`/`28` `MADV_HUGEPAGE` at `>= 2 MiB`).

Synthesis combines:
- Codex R2's benchmark-specific 8-byte dynamic hash slots (`op_index` pointing back into immutable `ops[]`, excluded from general AOT under Rule Z-6) with 32-op batched software prefetching, branchless float canonicalization/updates/rehash gathering, and `81%` stack / `62.5%` mapped load thresholds.
- Explicit 16-field SIMD vectors for benchmark-specific once-per-call lifetime key-shape resolution (`table_lifetime_reclaim`), plus a hybrid stack (`<= 14,336`) + single-page mapped shared-identity array.
- Explicitly omitted a hybrid dense integer array part (hashing dense integers instead), leaving `dense-cross` (`815 µs`) `2.2×–2.6×` slower than Neon R1 (`317 µs`), `general` (`334 µs`), and `swiss18` (`375 µs`).

CPU 3 serial protocol identical to `first.md` (`seed = 20261229`). 83/83 parity and zero warm/cold median JIT losses across all 83 regions. 16-pair AB/BA counts (`0.0147`–`0.0259` SMT sibling activity) require both order medians to agree.

| Comparison | `dynamic-width=74897` ns | `growth-cross` ns | `dense-cross` ns | `sparse-cross` ns | `churn-cross` ns | `handle-cross` ns | `scratch-rounds=65536` ns | `owned-slots=2048` ns | `shared-count=16384` ns | W/L/S |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| Synthesis (`entry.c`) | 7042430 | 481963 | 815006 | 813754 | 2299276 | 490288 | 99717 | 93766 | 2565 | – |
| vs Own (`entry.S`) | -4533492 | -372548 | -1067875 | -1126856 | -2242856 | -409280 | -7897150 | -7254337 | -777030 | 81/0/2 |
| vs Codex R2 | +1196862 | +230868 | +376706 | +382496 | +1230766 | -70042 | -218911 | -140719 | -4378 | 45/34/4 |
| vs Claude R2 | +1355885 | +183869 | +378554 | -6678 | +682233 | -12734 | -1176053 | -1164831 | -23189 | 59/21/3 |
| vs Neon R1 | +1300140 | -47824 | +501429 | -20614 | +151645 | -58626 | -9961062 | -6956881 | -361969 | 58/23/2 |
| vs General (`general`) | -2706495 | -313353 | +479042 | -868989 | -1180221 | -351503 | -4995778 | -7520376 | -690779 | 78/3/2 |
