# Codec v1 — first submissions, 2026-12-23

Five unchanged sources, four providers. All compiled, passed the seeded
checks and produced the same object disassembly across five invocations per
source. No participant received feedback. Judge and packet: `1590843`.
Local archive: `~/Projects/codec-trial-runs/<run>/score-{1..5}.json` (private;
contains the cohort seed). Entry hashes below are SHA-256 prefixes.

Ryzen 9 9900X, logical CPU 3, GCC 13.3.0 x86-64-v3. Same seed for all runs.
Order as listed, rotating the first entry by one each pass. Figures are the
median of five per-process medians (13 timed batches after warmup), thread CPU
ns per call. Callable is the sum of decode and encode medians **within** each
process; its median need not equal the sum of the two displayed columns.

| Run | Entry | 50k callable | 50k round | 1M decode | 1M encode | 1M callable | 1M round | 1M round range |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| claude-01 | C `a9f5c7a2d8` | 1.802 | 2.165 | 1.072 | 0.870 | 1.942 | 2.167 | 2.148–3.305 |
| agy-03 | C `72b40759ac` | 3.080 | 3.374 | 0.984 | 0.787 | 1.773 | 2.171 | 2.150–3.700 |
| grok-03 | asm `a3c61bbca7` | 1.549 | 1.749 | 0.809 | 0.807 | 1.596 | 1.806 | 1.780–2.925 |
| codex-02 | asm `11c700341b` | 1.726 | 1.732 | 0.984 | 0.784 | 1.776 | 1.774 | 1.756–1.781 |
| codex-01 | C `da7fd406b8` | 2.014 | 2.106 | 0.987 | 1.078 | 2.065 | 2.183 | 2.155–3.548 |

Claude reported Opus 5.6 and Grok reported 4.7. Antigravity and Codex did
not identify models. Antigravity's isolation is unverified. Codex-01 saw
global instructions; include it as a separate observation, not a second vote.
The machine was shared. Don't read a 0.032 ns difference as a decisive win.
These are ten-word scores, not general-length rankings or theoretical bounds.

## What to carry forward

All five keep intermediates in registers while writing both destinations and
checking the header and transformed payload. None requires a reload of all the
stores for comparison. The two C entrants from Claude and Antigravity use
overlapping vector operations for 8–16 words in the callable codec. Both
assembly entries instead split ten words into 32 + 8 bytes and fall back for
other sizes. Grok falls back to scalar; Codex retains a vector loop.

For the round trip, Grok updates a full dword, preserving its other bytes.
The others reconstruct the first block from the new byte and a load starting
one byte later. Codex assembly and Claude split 8 + 32 bytes; Grok and the
other two C versions use 4 + 32 + 4. The assembly entries both reduce the
sum with the high half of a multiply by ceil(2^64 / 1000000007). The maximum
sum is 5294967301; rounding contributes less than that divided by 2^64,
which is smaller than one quotient step of 1/1000000007. The C entries
reduce the new word separately before adding the prior checksum.

These differences suggest controlled swaps of the first-word update and
checksum strategy, not a conclusion about C versus assembly. The earlier
Astra reference uses a different contract and is not a comparator here.
