# Loop ring v1 — native reference and contract

Historical scoring only: see [full-domain revisions](../ring-v2/README.md).
For byte-pinned v1 judge replay use commit `5af2542b` before shared-oracle extraction.

[Source](../../../bench/loop_ring.lua) · [packet](TASK.md) · [ABI](ring.h)

The two helpers read every slot; the caller overwrites one slot **after** both
reads. Slot 1 is written at round `t`, not round 1 unless `t=1`. This is a
whole-program checksum, not a table API, a per-round callback or a timing of
call boundaries. No final table escapes. The two arguments, including table
length, remain runtime inputs. Compare the returned integer to tier 0's one
printed decimal integer. Argument parsing, allocation failures, printing and
instrumentation are outside the native call. Do not use a pre-filled input or
require a particular loop structure. No existing periodic prototype is evidence.

The domain covers both board pairs, empty iteration, singleton storage, lengths
both coprime to and sharing factors with 13, and counts before and after wraps.
The upper bounds keep a byte-per-element control small and an independent
linear oracle practical. Even at 4096, the combined reduction is at most
`12*t*(t+3)/2`; the largest pre-modulus checksum fits signed 64 bits and is
below 2^53. All indices and loop counters are exact. Reject inputs outside the
packet **before** any eventual specialization; no extrapolation of semantics.

The [tier-0 test](../test_ring.mah) pins 22 runs including both board answers
(865981136 and 905003143). The [judge](judge.zig) cross-checks a literal
array and two scans against a constant-storage recurrence: the old slot value
at round r is its initial one-based index modulo 13 if r ≤ t, otherwise
`(r-t)%13`. Preflight includes `(1000000,4096)`; for large inputs use the
recurrence, not billions of table visits. Each process computes 768 expected
answers once. It then checks every stored result outside the timed region,
including the warmup, and verifies FP controls after preflight calls and each
batch. No timed allocations. The incremental control instead keeps the array.

## Measurement plan (frozen before requests)

Use `just trial-test` then `just trial-pair ring-v1` with the [incremental
control](control/entry.zig) first and the [operator](reference/README.md)
second. Each isolated stage is limited to 512 MiB of address space and
10 CPU seconds, including the Zig build. One private seed across the cohort, CPU 3, no host isolation changes.
Score ns per whole call separately for the two distributions, not per guest
iteration. Batches amortize clock reads; 512 large calls rather than thousands
keeps the linear control within the same process budget. The two fixed lengths
are **not** a general distribution over lengths. Audit source, static data,
ABI, generated instructions and all memory effects before admitting evidence.

Private archive: `~/Projects/ring-v1-trial-runs/`. Follow the [operator
protocol](../README.md). Four independent requests, then one private revision
each and one separate Claude synthesis. No retries. Five rotating process
medians (range), 16 alternating AB/BA pairs for direct comparisons, sibling
activity recorded. Preserve rejected attempts. A revision failure retains its
last valid predecessor. Do not send the operator, oracle, seeds, scores of
others or this report to blind entrants. No compiler work before bounds.
## Frozen operator result — 2026-12-26

Ryzen 9 9900X, Linux x86-64-v3, Zig 0.17.0 ReleaseFast. Median ns/call
[range of 16 process medians] from private `operator/ab.json`:

| t | Incremental control | Periodic operator |
| ---: | ---: | ---: |
| 64 | 46673 [45849,49344] | 12.62 [12.37,19.57] |
| 16 | 187259 [184081,197205] | 12.32 [12.02,18.12] |

Operator faster in all 32 comparisons. Sibling busy median 10.8%, max 100%.
The operator replaces the round loop with a transient and periodic solution,
using 65,336 bytes of read-only data and at most four recurrence steps. The
first Zig compile exceeded the sandbox memory limit; materializing the derived
coefficients as literals fit the **unchanged** limit. This trades setup and
storage for execution. No compiler-speed, general optimality or JIT claim.

[Independent attempts and matched comparison](round-1.md).
[Private revisions](round-2.md).
[Synthesis and paired comparisons](synthesis.md).
