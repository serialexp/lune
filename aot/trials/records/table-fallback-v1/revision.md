# Table fallback v1 — revisions

After `4a1ec566`, three fresh private revision attempts (one per authorized route, no retries). Each provider saw ONLY the frozen packet (`TASK.md` `116d86e5`, `table.h` `6b9add20`), its own Round 1 source, GCC object disassembly, and 83 callable timing summaries. No tool use or outside context on any route. Private archives under `../table-fallback-v1-trial-runs/{codex,claude,agy}-r2/`.

Manual source and GCC object audit before scoring: zero external imports, zero writable static/BSS bytes (`0 B`), bounded stack (`<= 48 KiB`), zero FP control changes, and only allowed Linux syscalls (`9`/`11`, plus `28` `MADV_HUGEPAGE` at `>= 2 MiB` in Claude). Sizes below are executable, allocated immutable (rodata + unwind + notes), then writable in bytes.

- Codex R2 C, `9654/848/0` (`revision-codex.txt`). Replaces full key/value storage in the dynamic hash table with benchmark-specific 8-byte slots (`meta16 + target_id16 + op_index32`) indexing directly into the immutable `ops[]` buffer (valid under the benchmark contract, non-general for AOT — isolated in Gate 4), paired with 16-bit packed vectorized lifetime tables, fixed-key-order `Shape` extents, and dense handle arrays.
- Claude R2 C, `13099/920/0` (`revision-claude.txt`). Adds branchless integer-only binary64 integral-float canonicalization, caches hash bits in `Slot.meta` with branchless 64-slot gather on growth, branchless prefetch, and adds a benchmark-specific shared key-layout + 9 B/entry direct handle table in `table_lifetime_reclaim` (contrast with Claude R1's general `Compact` hash tables).
- Neon R2: failed (`revision-agy.txt`). Returned a complete SwissTable (`CTRL_EMPTY = 0x00` 32-byte `MetaGroup`) implementation with general dynamic lifetime tables (`51,066 B` source), but GCC compiled `.text` to `19,494 B`, exceeding the `16,384 B` object budget (`945 B` allocated immutable, `0 B` writable). Preserved as `failed` with zero retries; Neon R1 (`first-agy.txt`) remains accepted for Gate 4 synthesis.

CPU 3 serial protocol identical to `first.md` (`seed = 20261229`). 83/83 parity and zero warm/cold median JIT losses across all 83 regions for both accepted revisions. 16-pair AB/BA counts (`0.0049`–`0.0258` SMT sibling activity) require both order medians to agree.

| Entry | `dynamic-width=74897` ns | `growth-cross` ns | `dense-cross` ns | `sparse-cross` ns | `churn-cross` ns | `handle-cross` ns | `scratch-rounds=65536` ns | `owned-slots=2048` ns | `shared-count=16384` ns | `dynamic-width=74897` warm/cold us | Peak RSS there (KiB) | calls | ELF B | vs R1 (W/L/S) | vs own (W/L/S) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|
| Codex R2 | 5931840 | 254136 | 451626 | 442349 | 1145015 | 571871 | 322864 | 241403 | 7183 | 14222/16270 | 33600 | 12 | 11944 | 82/0/1 | 82/0/1 |
| Claude R2 | 5743567 | 302537 | 436217 | 826999 | 1608603 | 512009 | 1287642 | 1265651 | 26159 | 14815/17294 | 36076 | 19 | 15488 | 68/11/4 | 81/0/2 |
| Neon R2 | failed | – | – | – | – | – | – | – | – | – | – | – | – | – | – |
