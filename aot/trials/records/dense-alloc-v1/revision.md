# Dense allocation — revisions

After d183e930, three fresh private attempts. No retries. Matched reconstructed
prompts and argv: Claude and Codex saw their own source, disassembly, 49
callable and process summaries each. Masked --no-server Neon saw only the
resource category. No apparent outside context or tools. As in round one,
requested Neon and default Codex models were not independently reported.
Private archives ../dense-alloc-v1-trial-runs/{claude,codex,agy}-r2/.

Manual review before timing: GCC objects have only internal calls/branches,
bounded stack, no FP control writes, and only mmap/munmap/mremap/madvise
(9/11/25/28), private anonymous RW mappings and MAYMOVE. Sizes below count
text/allocated immutable including notes and unwind/writable in bytes.

- Claude C, 4169/512/64640. Same 63-unit bitmap. Earlier huge-page advice
  at 192 KiB tails; capacity clamped to actual mapping. Four cached slots
  bounded by 32 MiB usable, drained on final free. Copy or remap on growth.
- Codex C, 2527/408/65536. Two lists plus direct fallback. Aligned descriptor
  successors cannot equal sentinel 1. Removal adds adjacent capacities;
  exclusion permits overlapping moves only to the left. 384 KiB threshold
  or pool spill, 32 MiB arena, direct remap only with a single occupant.
- Neon C, 5846/560/61312. No break arena now. Inline private payloads, sorted
  pool spans and up to four cached mappings totaling at most 16 MiB. Inline
  identity tested before treating payload as capacity. Doubled remap retries
  exact, whole mappings advised from 2 MiB. No valid first round to pair.

All 49 process regions matched per entry, no warm/cold median JIT losses.
Same serial CPU 3 protocol as first.md. Order-consistent faster/slower/split
counts from 16 alternating pairs; per-region results in adjacent TSVs.

| Entry | 1M words ns | grow 262144 ns | 32 cycles warm/cold µs | peak B there | calls there | ELF B | vs R1 | vs own |
|---|---:|---:|---:|---:|---:|---:|---|---|
| Claude |420057|323205|1429/1464|2109440|131|19984|38/2/9|48/0/1|
| Codex |426088|321422|1487/1526|2113536|99|18240|35/1/13|48/1/0|
| Neon |420528|577462|2620/2708|409600|67|21720|–|23/18/8|

Faster repeated 512 KiB sessions coincide with about 2 MiB peak instead of
0.4 MiB. These revisions changed more than one parameter. No attribution or
compiler transfer follows from this comparison alone.
