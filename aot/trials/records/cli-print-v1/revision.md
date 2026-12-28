# CLI print v1 — private revisions

Each fresh prompt was the exact original plus its own sanitized failure only.
No first-round entry survived; no matched R1→R2 measurement is possible.

- Claude: no evidence of outside context. Accepted unchanged GNU C. The
  192-bit integer constant recurrences build a read-only 617×16-byte power
  table. The power index stays in 0..616, the normalized product scales by a
  small nonnegative shift, and the exact integer shortcut checks finite
  magnitude below 2^53. Fixed-size byte copies instead of raw vector pointer
  casts; the source copy path is guarded by span length, including null empty
  strings. Output owns 128 bytes of slack after each 4096-byte block. Full
  blocks of a long immutable string can go straight to the callback; the
  suffix remains buffered. No single short write implies success. Inspection
  found the three syscall sites in process entry/helper code, a stack frame
  below 5 KiB plus caller, no zmm, mutable data or external support symbols.
  Sample coverage is not an exhaustive proof for 2^64 float bit patterns.
- Codex: no evidence of outside context. Reviewed unchanged C; object
  inspection rejected a `memset` import with the frozen flags. No linking,
  execution, changed flags or repair.
- Antigravity: embedded Neon requested, model unreported. No indicators of
  outside context in the returned answer. Unchanged C rejected at isolated
  object inspection: forbidden `__stack_chk_fail` import. No linking,
  execution or repair. The Linux entry also proposed `exit_group` before
  `exit`; no syscall equivalence assumption is needed for the build rejection.

## Measurements

CPU 3, same private seed. Each accepted entry has five separate callable
medians of 13 samples; each process replay has three warm and three cold
samples per region, status and bytes checked against tier zero. Tables include
all 73 regions; per-stream times are not per-argument times. The AB/BA files
use 16 alternating pairs, new minus old, with separate order medians.

Claude: 5738 B executable object sections, 9912 B rodata including constants,
10384 B allocated non-code including unwind and note. Mixed holdout: 24736 B
stripped executable including descriptors, 196608 B peak RSS, 4 syscalls,
79/119 µs warm/cold CPU, 3386 ns callable. Zero JIT process losses. Faster
than the assembly in both callable orders in 71 regions, ties or split in two
(zero length and zero arity), slower in both in none. Mixed and all-float
paired deltas −1382.5 and −1583 ns/stream; median sibling busy 0%. At 32768
string bytes plus LF: 4 vs 11 process syscalls, 391 vs 752 ns unpaired.
Not a causal attribution across different implementations.
Only one eligible numbered entry remains across both rounds. The checked
synthesis protocol requires two distinct submissions. No synthesis request,
no substituted operator control, and no bounds or transfer claim.
