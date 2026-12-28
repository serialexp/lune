# Tagged conversion — private revisions

After cff1f0f9 three fresh checked revisions, six attempts consumed, no
retries. Prompts verified to contain the frozen question and either the
pinned lane's own callable, process, disassembly and source evidence or a
resource-category rejection. No outside-context or tool indications on
review; Neon masked with --no-server. Private lanes {claude,codex,agy}-r2
under ../cli-number-v1-trial-runs/. Same seed, CPU 3 and sampling as first.md.

- Claude exceeded the isolated object budget, never linked. Keep R1.
- Codex uses 27-spaced coarse powers and an exact small remainder, bounded
  128-byte suffix scans, separate hex rounding and offset-based comparison
  of two 80-word integers. Largest stack subtraction 1320 B.
- Neon uses 27-step power composition, four-digit wrapping Horner groups,
  bounded eight-byte loads and 100-word 32-bit arrays for midpoint replay.
  Largest stack subtraction 856 B. No valid R1 for pairing.

Both accepted unchanged: no imports, syscall or FP-control writes, v3 code,
all 56 regions matched, zero JIT warm/cold losses. Five callable processes
and three whole-program pairs each. Mixed holdout 196608 B peak, three
syscalls. Precision=900 four syscalls. Report all regions, not just the table.

| Entry | text / other / mixed ELF B | mixed ns | mixed warm/cold µs | 900 digits × 256 ns | vs R1 | vs own |
|---|---:|---:|---:|---:|---:|---:|
| Codex |6579 / 2056 / 22008|2054|90/120|9408|52/0/4|52/1/3|
| Neon |7644 / 1552 / 22552|2094|99/166|17582|n/a|53/0/3|

16 alternating pairs per comparison. Faster/slower/split requires both
order medians to agree; zero counts as split. SMT sibling medians 0–0.2857.
Codex R2 reduced precision=900 by 132527.5 ns paired against its R1, mixed
by 305.5 ns. All four distinct accepted entries go to numbered synthesis.
