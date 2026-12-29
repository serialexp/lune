# Record shape — separate synthesis

After f9a100fd, one fresh default Claude request (`claude-opus-5-6`). Five
distinct accepted entries (three first-round, two revised), numbered with only
source, GCC object listing, callable ranges and process metrics. Verified
rebuilt prompt and profile, identity/seed exclusion and response (`events: 1`,
`transcript_sha256: a4999dfc...`); no apparent tool use or outside context.
Private `../record-shape-v1-trial-runs/synthesis-inputs.json` and `synthesis/`.
Seven paid requests consumed across both rounds and synthesis. No retries.

Manual C and GCC object audit before scoring: 13,861 executable bytes (`.text`
12,745 + `.text.unlikely` 1,116), 9,440 allocated immutable bytes (8,192 B
`churn_tab` + 360 B constants + 32 B note + 856 B `.eh_frame`), 0 writable
static/BSS bytes. Zero external imports (all 15 `call` targets internal), zero
FP control changes, bounded stack (~50 KiB worst case <= 64 KiB limit), and
only allowed Linux syscalls (`9/11/28`, anonymous RW private, `MADV_HUGEPAGE`,
`MADV_POPULATE_WRITE`), with `munmap` before every return following `mmap`.

Starting from the fastest accepted entry (Claude R2), synthesis changes four
mechanisms:
- `record_churn`: keeps the table base in one register, replaces scaled `lea`
  row lookup with a 512-entry stack pointer table (`n >= 4096`) indexed by the
  low 9 bits of `i ^ prev` in parallel with the 64-bit multiplies, and folds
  bit 63 via `addq`/`adcq`.
- Inexact `sum_scale`: adds binade-invariant block summation (`sum_step` +
  `ordered_sum`) checking no binade exit and no exact rounding ties, falling
  back to ordered scalar addition otherwise, plus early non-finite tail check.
- Small `n`: adds a 3-row scalar stack path (`run_tiny`) and an 8 KiB stack
  path for `n <= 1024` (`run_stack_small`) ahead of the 40 KiB `n <= 5120` path.
- Huge-page threshold: lowers `HUGE_MIN` from 1 MiB to 640 KiB, rounding
  `retained=87381` (699 KiB) and `retained=116508` (932 KiB) up to a 2 MiB huge
  page (cutting CPU by 35–55 µs while raising Peak RSS there to 2,060 KiB — an
  explicit speed-vs-memory trade-off).

CPU 3, serial, five processes × 13 sessions per region. Matched three warm/cold
pairs per engine and `strace -c` separately; 44/44 parity and zero median JIT
losses across all 44 regions (warm and cold). 38,848 B ELF. `retained=1024`:
1,483 ns callable (53/82 µs warm/cold, 3 calls); `retained=32768`: 63,489 ns
(133/147 µs, 6 calls); `retained=262144`: 416,019 ns callable (470/516 µs
warm/cold, 2,109,440 B / 2,060 KiB peak, 7 calls); `retained-full=262144`:
649,226 ns (722/762 µs, 2,060 KiB, 7 calls); `churn=4096`: 10,800 ns;
`churn=524288`: 1,351,211 ns (1,422/1,471 µs, 3 calls). 16-pair AB/BA blocks
(0.0000 SMT sibling activity): faster/slower/split vs own **40/0/4**, Claude R2
**35/2/7**, Codex R2 **40/2/2**, Neon R1 **40/3/1**. Neon R1 remains lowest
Peak RSS on selective `retained=262144` (768 KiB vs 2,060 KiB). Not a universal
winner or compiler admission.
