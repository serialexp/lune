# CLI print v1 — native trial

Gate 1 audited at `2fcf9aad`, route fixes `09a3f9a0`. Only TASK.md and print.h
are public packet material. No changes to compiler support. This measures
output after argument evaluation, not object identity assignment, expression
evaluation, parsing CLI numbers, or printing arbitrary unevaluated scripts.
The unchanged public `capability/language/varargs_print_tail.lua` at open corpus
`ded81e12` emits `arguments` and `arguments\tx\tnil\t6` with argument `x` at
tier zero. Its empty tail, mixed types and tabs motivate the stream interface.
No claim that descriptor execution measures the cost of compiling a script.

## Sampling and verification

Use one private nonzero u32 seed, split per mode by `cases.zig`. The region
order in `workloads.mah` is zero-based below. One callable unit is the entire
stream, not a formatted scalar or a write. No pooling across modes.

- 0–9: ten exponent anchors from 0 to 2047, seeded fractions and both signs.
- 10–28: every signed decimal width with lower, upper and mixed magnitudes.
- 29–40: extrema, specials, neighbors of powers of ten including both display
  cutoffs, nearest/even decimal ties at 2^50, subnormals, mixed embedded bytes,
  full buffer ±1 including LF, line flushes, interrupted short writes and a
  real zero-step runtime error following stdout. The last two inject EINTR
  on calls 1 mod 3 and otherwise accept at most seven bytes, callback only.
- 41–50: ten fraction anchors (0 through all ones) crossed with 64 exponents.
- 51–60 and 61–70: ten span anchors through 32768 and ten arities through 63
  including print(). Process output stays within the unchanged capture cap.
- 71–72: 256 mixed integer/float and 256 binary64 private bit patterns.

The judge also checks 128 more seeded batches, null empty spans, partial-line
errors, zero and negative writes, empty stream, 65536 events and 1 MiB span
without growing capture memory. These last limits are callable correctness
controls, **not** process timing evidence at 1 MiB or 65536 events. Real file
output is full-buffered; line mode is checked at each callback boundary, not
by assuming that every LF in a raw string is an end-print. Manual source and
object review remains necessary for e.g. stack, v3, nonvolatile registers,
in-bounds accesses, syscalls and absence of undefined behavior.

`reference/entry.S` uses integer reciprocals, digit pairs, normalized powers
and interval shortening with ties-to-even, a 4 KiB stack buffer, retry loop
and no libc. `zig run aot/blind/cli-print-v1/powers.zig` prints the table
following `.Lpow:` on stderr. It is a generator, not a timed entry. The oracle
uses tier-zero `io.formatFloat`; `streams.mah` independently materializes exact
binary values as source and descriptors, not pre-rendered number strings.
The script side runs the actual CLI with `x`; the assembly image contains
its input data. Previous AOT and VM results include their own image costs.

## Replay from the checkout

```text
ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local just trial-test aot-source-test
./zig-out/bin/mahina aot/blind/cli-print-v1/process.mah ../cli-print-v1-trial-runs ../dense-loop-v1-trial-runs/gate5-baseline 3 <private-seed-file>
./zig-out/bin/mahina aot/blind/cli-print-v1/report.mah <new-run-directory> <new-run-directory>/regions.tsv
```

Omit the seed file only for a new draw. `check` instead runs selected controls;
a fifth argument selects a single 1-based region for diagnosis. Callable: one
warmup then 13 thread-CPU samples including checked sink. Process: tier-zero
bytes/status oracle, each engine checked before measurement, three rotations,
verified file cache eviction then warm launch, wait4 CPU and maximum RSS,
separate strace count and on-disk executable size. Static entries are stripped;
VM size is the actual archived CLI, not a stripped estimate. Same-commit
ReleaseFast VM and previous compiler at `4c6c8381`; see baseline SHA256SUMS.
Private records and raw samples stay outside git. Before opening any lane,
obtain steering audit, pin the record, verify replay against that pin and
retain the masked Antigravity profile. No improvement or admission follows
from local controls alone.
For a manually reviewed and scored entrant, append `<entry.c-or-S> <score-1.json>`
after the seed file instead of a diagnostic index. The native-only path checks
source, object, judge, toolchain, flags and disassembly against that score, uses
only trusted control descriptor exports, and checks every process against tier
zero. Pass `native` as the final report argument to compare against frozen JIT
medians. One first and one fresh revision per Claude default, Codex default,
masked embedded Neon high; only one separate Claude synthesis after both seals.
Failures consume attempts. Never retry or promote a failed row.
