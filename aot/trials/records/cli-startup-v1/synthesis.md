# Startup — separate synthesis

After `4e91d831`, one fresh Claude request with the packet and five numbered
accepted sources, disassemblies and summaries (Codex R2, Claude R1, Neon R2,
Codex R1, Claude R2). No provider names, rankings, judge or private inputs.
Seven requests consumed. Private `../cli-startup-v1-trial-runs/synthesis/`.
Reviewed before extraction; no outside context indicated. Unchanged assembly.

Zero-extended selectors keep the second scan address on the first NUL or
one byte beyond a nonzero byte. All 32 bytes must pass before a vector load;
the scalar head guarantees the 34 bytes of lookbehind for the overlapping
terminal window, including the NUL to reject truncation. Three nibble tables
classify adjacent bytes; saturating subtraction checks continuation demand
from the preceding two longer lead distances. Three saves align the callback;
unsigned (return−1) checks progress after EINTR. Only Linux glue uses syscalls.

CPU 3, five callable processes, 2092 B text including tables and diagnostic,
zero other allocated bytes, 2704 B ELF. No args / ASCII 32768 / valid / invalid
281 / 4489 / 2675 / 2164 ns; mixed valid and invalid warm/cold 151/206 and
151/224 µs, 196608 B peak, 1/2 traced calls. All 64 regions matched with
zero warm or cold JIT losses. See synthesis-regions.tsv and synthesis-vs-*.tsv.

16 alternating pairs per comparison, both order medians agree or split.
Faster/slower/split vs own 53/1/10, Claude R1 38/11/15, Codex R1 40/1/23,
Claude R2 3/50/11, Codex R2 26/10/28, Neon R2 28/13/23. Sibling busy
medians 0.6333–1.0. Not a universal improvement; retain scalar alternatives.
