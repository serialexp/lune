# Dense loop v1 — separate synthesis

After `11dfe97a` and `85d9ef5b`, one fresh `just trial-synthesize dense-loop-v1`
request, Claude default (reported `claude-opus-5-6`). Only numbered accepted
entries: Codex r2, Claude r2, Codex r1, in that order. No operator reference,
failed submissions, identities, rankings, judge, seed or instructions from
other responses in the prompt. The CLI received 224501 bytes including the
original task and header. Private archive: `../dense-loop-v1-trial-runs/synthesis/`.
No external context or tool use evident in the answer. This is not a blind entry.

The unmodified C takes the reflected counts and compact heads from the first
numbered entry and a 16-cell writer like the second. `_mm_cvttsd_si64` is
GCC's x86 intrinsic (`emmintrin.h:902`), not an out-of-range C conversion;
`vcvttsd2si` yields the indefinite integer on masked invalid input. It tests
−2^63 separately from NaN and out-of-range directions. The exact fixed-point
path retains the [revision](revision.md) proof. All byte shifts are bounded;
constant-offset heads fit 242 and the full sum is below 2.1e11. The two-cell
head is reached only at count ≥2. Unaligned accesses use the alignment-1
vector types. Before four aligned stores the 0–3 word peel leaves ≥29 words;
the backwards tail stays within that run. Only local calls, small fixed stack,
4087 bytes of text, 280 constant bytes, no writable data or non-v3 instructions.

Same 129-region protocol as [first.md](first.md). The [unpaired table](synthesis-regions.tsv)
records five callable runs and three verified cold/warm process repetitions.
At n=65536: 23925.4375 ns/call; warm/cold 502000/687000 ns per 16 records,
393216 peak bytes, 5976 ELF bytes, four syscalls. All warm/cold process medians
were below frozen JIT; compared to Claude r2 only 29/13 were lower and compared
to Codex r2 only 6/3. Against operator replay 112/105 were lower and 75 used
less RSS; the other 54 tied RSS. No process dominance. The process blocks are
not paired, so do not attribute differences in startup time to the ramp.

## Alternating pairs

Each `synthesis-vs-*.tsv` uses one compile per side, 16 fresh pairs on CPU 3,
same judge and seed. New = synthesis. Negative delta favors synthesis; both
order medians must agree to call the direction consistent. Counts are
lower/higher/split-or-tied. No reduction across unlike regions or blocks.

| Old | Directions | SMT sibling median | n=65536 paired delta ns | Holdout delta ns |
|---|---:|---:|---:|---:|
| Claude r2 | 56/38/35 | 19.31% | +1163.41 (split) | +79.47 |
| Codex r2 | 15/51/63 | 13.66% | +2013.78 | +14.44 (split) |
| Operator | 112/5/12 | 22.59% | −43509.94 | −7030.06 |

Synthesis consistently beat the operator in all 16 pairs at the maximum,
holdout, recovery and four passes, but not every region. It did not improve
both latest valid entrants across the domain. No valid Antigravity entry.
