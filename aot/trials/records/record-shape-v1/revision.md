# Record shape — revisions

After 5a24c892, three fresh private revision attempts (one per authorized route,
no retries). Each provider saw ONLY its own frozen packet, its own Round 1
source, GCC object disassembly, and 44 callable/process summaries. Masked
`--no-server` Neon received its 206 KiB revision prompt over `--input-format
stream-json` stdin (exceeding Linux's 128 KiB argv limit) and timed out at the
12-minute `--print-timeout` with `no completed answer` (`events: 3`,
`transcript_sha256: 0418e5fd...`); preserved as failed with zero retries.
No apparent outside context or tool use on any route. Private archives under
`../record-shape-v1-trial-runs/{claude,codex,agy}-r2/`.

Manual source and GCC object audit before scoring: zero external imports, zero
writable static/BSS bytes, bounded stack (<= 64 KiB), no FP control changes,
and only allowed Linux syscalls (`9/11/28`). Sizes below are executable,
allocated immutable (rodata + unwind + notes), then writable in bytes.

- Claude R2 C, 10160/9104/0 (`revision-claude.txt`). Keeps 8 B/rec packed rows
  and 5120-row stack fast path, replaces `b1_pass` with `_mm256_permutevar_ps`
  for the 7 non-toggling rows of every 8, separates the rare 2^63 crossing into
  cold `b2_cross`, generalizes exact-sum scale folding to any `n`, rounds 1–2 MiB
  mappings up to a 2 MiB huge page with `MADV_HUGEPAGE`/`MADV_POPULATE_WRITE`,
  and replaces `record_churn` with an 8 KiB constant LUT indexed directly by top
  6 bits of `m * M31` + bits 6..8 and 63 of `m` (zero `% 31` correction step,
  ~12-cycle `prev` loop-carried chain).
- Codex R2 C, 12205/1432/0 (`revision-codex.txt`). Keeps 8 B/rec packed rows
  (6144-row stack fast path, 32-row scalar fast path, syscalls 9/11 only),
  upgrades `populate`, `full_fields`, and `finish_rows` to AVX2 (four modular
  progressions avoiding division by 97), builds a per-call 1024-period active
  offset list, and shortens `record_churn` with branchless weight LUT (256 B)
  and 68-bit reciprocal `% 31`.
- Neon R2: failed (`revision-agy.txt`, 12m timeout / `no completed answer`;
  no retry). Neon R1 remains accepted for Gate 4 synthesis.

CPU 3 serial protocol identical to `first.md`. 44/44 parity and zero warm/cold
median JIT losses across all 44 regions for both accepted revisions. 16-pair
AB/BA counts require both order medians to agree.

| Entry | `retained=1024` ns | `retained=32768` ns | `retained=262144` ns | `retained-full=262144` ns | `churn=4096` ns | `churn=524288` ns | `retained=262144` warm/cold µs | Peak RSS (KiB) | calls | ELF B | vs R1 (W/L/S) | vs own (W/L/S) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|
| Claude R2 | 1503 | 63569 | 420177 | 667841 | 10961 | 1377790 | 474/505 | 2060 | 7 | 34736 | 41/0/3 | 41/1/2 |
| Codex R2 | 2975 | 114544 | 987770 | 1789661 | 15419 | 1957867 | 1058/1098 | 1920 | 5 | 29096 | 41/0/3 | 40/1/3 |
| Neon R2 | failed | – | – | – | – | – | – | – | – | – | – | – |
