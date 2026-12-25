# Grid proof v1 — operator record

The [packet](TASK.md) freezes a compiler subproblem, not another runtime
implementation. The source compiler already validates the domain and computes
the prefix and bias. For every admitted input require the same rejection or
**all** the same correction words. No answer tables, specialization to timing
inputs, approximate answers or new runtime checks. Times exclude parsing,
emission and mapping. Do not project them onto whole-compilation speed without
porting the idea independently and running the frozen-image A/B.

## Before invitations

The [control](control/entry.zig) is a scalar transcription. The [independent
reference](reference/entry.zig) tests sixteen translations in parallel. The
starting and bias positions must be more than 32 times the larger of one ulp
and the first term magnitude from either edge. Magnitudes are nonincreasing;
each rounded move consumes at most 1.5 such units. This leaves ample room for
both parity probes, even with rounding in the bound. Skip this optimization
at the highest normal exponent. Equal translations from adjacent bias points
cover both possible rounding parities; sum their integer changes modulo 2^64.
On uncertainty take a literal step. Linear time, bounded stack, no heap or
per-term storage. This is not an optimality claim.

CPU 3, Ryzen 9900X, Zig 0.17.0 ReleaseFast x86-64-v3. `just trial-pair`
with 16 alternating pairs, one warmup and 13 calls per size per process.
Private archive `~/Projects/grid-proof-v1-trial-runs/operator/ab.json`.
Median ns/term, control → reference: 5M 1.00577 → .40668; 50M 1.01955 →
.40844. Median paired ratios .40222 / .39866; reference won all 32. Shared
host; median sibling busy 11.2%, peak 98.2%. Keep the same private seed and
judge object for submissions. Five rotated processes for each valid response,
16 alternating pairs for revisions and synthesis. One fresh attempt per
provider per round, then one separate Claude synthesis. No retries or repairs.

[Initial submissions](round-1.md) · [Private revisions](round-2.md) ·
[Separate synthesis, direct comparisons and transfer checks](synthesis.md).
