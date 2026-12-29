# Record shape — first round

Freeze 39450304. One request per authorized route (Claude, Codex, Neon), no
retries. Verified prompt bytes, model requests and recorded argv against the
frozen packet (`TASK.md` `74a2d32f`, `record.h` `1a21a712`) and read every
submitted source and GCC disassembly before scoring. No apparent tool use or
outside context. Neon ran masked with `--no-server`; neither its model nor
Codex's was reported independently. Private `../record-shape-v1-trial-runs/`
holds `claude-r1`, `codex-r1`, `agy-r1` with response/transcript digests,
`own/`, `local.jnaF6Ee2` seed, and all callable/process/paired reports. No
compiler admission.

Inspected source and GCC disassembly before scoring. Section sizes below are
executable, allocated immutable (including rodata/unwind/notes), then writable.
Zero external imports, zero FP control changes, bounded stack (<= 64 KiB) and
only allowed Linux syscalls (`9/11/28`) observed.

- Claude C, 9937/1848/0 (`first-claude.txt`). Packs each row into 8 B/rec for
  `n <= 4,000,000` (26-bit biased id, 9-bit weight, active/present bits, 26-bit
  signed bonus) with 24 B/rec wide fallback, 40 KiB stack fast path (`n <= 5120`),
  0 B/rec precomputed 32-entry scale table plus exact-sum fast path, AVX2
  populate/B1/digest/full-partner loops, and `MADV_HUGEPAGE`/`MADV_POPULATE_WRITE`
  advice (syscalls 9/11/28). `record_churn` uses a 1 KiB constant LUT and
  parallel reciprocal `% 31`.
- Codex C, 6466/288/0 (`first-codex.txt`). Packs each row into 8 B/rec (weight,
  partner id low byte, present bit, 32-bit payload holding bonus or creation
  id), 32 KiB stack fast path (`n <= 4096`), 0 B/rec scale table, exact stride
  recurrence skipping inactive rows in selective mode, syscalls 9/11 only.
- Neon C, 11889/976/0 (`first-agy.txt`). Full mode uses 8 B/rec packed rows
  (18 B/rec wide fallback above `n = 4,190,000`); selective mode stores ONLY
  active rows (`~25%`) plus a 64-row rank bitset/prefix index (`~3.19 B/rec`,
  fitting `n = 262144` in L2!) and recomputes inactive partners branchlessly in
  registers. 32 KiB stack fast path, syscalls 9/11 only. `record_churn` uses
  mode-specialized branchless reciprocal arithmetic and precomputed 62-entry
  scale tables.

CPU 3, serial, five processes × 13 sessions per region. Matched three warm/cold
pairs per engine and `strace -c` separately; 44/44 parity and zero median JIT
losses across all 44 regions (warm and cold) for all three entries and own
reference. 16 callable AB/BA pairs vs own (0.0000 SMT sibling activity).
Faster/slower/split counts require both AB and BA medians to agree.

| Entry | `retained=1024` ns | `retained=32768` ns | `retained=262144` ns | `retained-full=262144` ns | `churn=4096` ns | `churn=524288` ns | `retained=262144` warm/cold µs | Peak RSS there (KiB) | calls | ELF B | vs own (W/L/S) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|
| Own (`entry.S`) | 8566 | 234759 | 1940154 | 2668958 | 18084 | 3167743 | 2026/2206 | 8448 | 5 | 17264 | – |
| Claude R1 | 3026 | 91001 | 637945 | 826788 | 15499 | 1940705 | 700/724 | 2060 | 7 | 27280 | 40/2/2 |
| Codex R1 | 4669 | 177823 | 1531959 | 2684768 | 16902 | 3330367 | 1598/1677 | 1920 | 5 | 22184 | 26/15/3 |
| Neon R1 | 4368 | 151263 | 1297981 | 2413610 | 11952 | 2214438 | 1393/1492 | 768 | 5 | 28344 | 38/3/3 |
