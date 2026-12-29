# Call and closure — first round

Freeze `565eb72c` (commit `1071c032`). One request per authorized route (Claude, Codex, Neon), no retries. Verified prompt bytes, model requests, and recorded argv against the frozen packet (`TASK.md` `616b0872`, `closure.h` `8f8260a6`) and manually audited every submitted source and GCC disassembly before scoring. No tool use or outside context. Neon ran masked with `--no-server`; neither its model nor Codex's was reported independently. Private `../call-closure-v1-trial-runs/` holds `claude-r1`, `codex-r1`, `agy-r1` with response/transcript digests, `own/`, `audit-preview/seed` (`258641010`), and all callable/process/paired reports. No compiler admission.

Inspected source and GCC disassembly before scoring. Section sizes below are executable, allocated immutable (including rodata/unwind/notes), then writable. Zero external imports, zero FP control changes, bounded stack (`<= 64 KiB`), and only allowed Linux syscalls (`9`/`11`) observed.

- Claude C, `7071/808/0` (`first-claude.txt`). Branchless `cmov` 4-way Phase A dispatch with `v2d` SIMD scale update using `-0.0` as IEEE RNE additive identity; 16-byte packed `Cell` (`57`-bit `acc` + `1`-bit hit parity + `6`-bit `step` + `double scale`) with 32 KiB stack fast path (`m <= 2048`) and exact `M = ceil(2^(63+l)/m)` reciprocal; branchless 3-state `cmov` + `btq` tail chain; and benchmark-specific `O(log n)` mod-512 / mod-16 bottom-up tree table merge (~33 KiB stack).
- Codex C, `5758/640/0` (`first-codex.txt`). Direct 4-way Phase A dispatch; 16-byte packed `Cell` (`57`-bit `acc` + `1`-bit hit parity + `6`-bit `step` + `double scale`) with 32 KiB stack fast path (`m <= 2048`), fast remainder, and separate `probe_hits` counter; direct jump-threaded 3-state tail loop; and benchmark-specific mod-512 subtree memoization (`TreeCache`, 16 KiB stack).
- Neon C, `9439/840/0` (`first-agy.txt`). Branchless 4-way Phase A dispatch specialized on `flags & 2`; 16-byte `Cell16` (`int32_t acc`, packed `uint32_t step_hits`, `double scale`) for `m <= 1,048,576` with 24-byte `Cell24` wide fallback, 16 KiB stack fast path (`m <= 1024`), and exact 63-bit Granlund-Montgomery reciprocal; branchless 3-state tail loop; and AVX2 16-leaf/8-leaf integer divide-and-conquer reduction paired with `O(log n)` period-16 `tree_scale` DP (no mod-512 integer memoization).

CPU 3, serial, five processes x 13 sessions per region (`seed = 258641010`). Matched three warm/cold pairs per engine and `strace -c` separately; 46/46 parity and zero median JIT losses across all 46 regions (warm and cold) for all three entries and own reference. 16 callable AB/BA pairs vs own (`0.0000`–`0.0234` SMT sibling activity). Faster/slower/split counts require both AB and BA medians to agree.

| Entry | `dispatch-m=1024` ns | `dispatch-m=65536` ns | `dispatch-skew=65536` ns | `dispatch-steps=524288` ns | `recurse-tail=524288` ns | `recurse-n=131072` ns | `recurse-mode1=131072` ns | `dispatch-m=65536` warm/cold us | Peak RSS there (KiB) | calls | ELF B | vs own (W/L/S) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| Own (`entry.S`) | 20428 | 1775445 | 3222014 | 1279015 | 463047 | 241613 | 377387 | 1928/1922 | 1920 | 5 | 17712 | – |
| Claude R1 | 22472 | 1281611 | 2028749 | 1405923 | 746308 | 9207 | 190326 | 1399/1400 | 960 | 5 | 23320 | 27/16/3 |
| Codex R1 | 18174 | 1490301 | 3045434 | 1160012 | 417673 | 4218 | 93505 | 1613/1615 | 960 | 5 | 21848 | 31/12/3 |
| Neon R1 | 19046 | 1066097 | 2856540 | 1687511 | 383639 | 70602 | 165800 | 1198/1251 | 960 | 5 | 25712 | 27/16/3 |
