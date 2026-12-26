# Private cyclic overwrites feeding an affine carry

[Source](../bench/loop_ring.lua) · [frozen contract](blind/ring/TASK.md) ·
[measured independent witness](bounds/ring/README.md) · [operator algebra](blind/ring/reference/README.md)

This is the historical v1 transfer, not a full-domain optimum. [V2](blind/ring-v2/README.md)
reopens selection before another transfer and compile-speed pass.

## From the witness to obligations

| Native effect | Necessary proof | Counterexample / recovery |
| --- | --- | --- |
| No table allocation, loads or mutation | Fresh private dense array, both reductions pure, sole update after checksum, no escape | A helper writes, returns the array or observes an earlier update: reject the chunk |
| Two dynamic arguments | Supplied numeric integers n=0..1M and t=1..4096; initialization and reduction loops visit 1..t | Zero length, missing input or fractional count: no entry; do not reinterpret defaults |
| One weight `I+L*i` | Both scans observe the same table; exact nonnegative intermediates throughout, including unreduced carry | A hole, nonlinear weight or inexact integer invalidates the replacement |
| Phase lookup | Old value comes from initialization or the write t rounds ago; read before write; two spare slots and injective high nibbles | At n=t the first cell still contains 1. Correct **both** endpoints; do not treat it as steady at initialization |
| Power and row lookup | Precompute every length 1..88, not measured arguments. `q=floor(n/t)` by ceil reciprocal since n(t−1)<2^32 | q=0 takes the transient, t>88 derives a row on demand, no out-of-range load |
| Fractional high multiply | All weighted terms nonnegative, total weight below `2^64/M` | Negative weights or excessive range: reject, no approximation of the checksum |

The hand-built semantic input is [Fold](ring.zig), not loop names or literal
checksums. Let S[k] be the weighted sum **before** update k and C[k] the
checksum after round k. With base B, define H[k]=(B−1)C[k]+S[k]. Then
H[k+1]=B(H[k]+S[k+1]−S[k]). The virtual zeroth delta subtracts I+L;
add it to the starting sum and include `(B−1)*initial` in H. At the first
wrap subtract I+L from both steady endpoints to account for the slot still
holding 1. Their difference is unchanged. For n<t the incremental path uses
only first writes and never reads an uninitialized cell.

Generalize the operator's per-stream potential to `(I+L*(j+1))*u[p]+v[p]`.
For a geometric stream, `u[next]=B*(u[p]+p)` and `v[next]=B*v[p]−L*u[next]`.
For the ordinary sum use B=1 and center the stream at `(period−1)/2` in the
residue field. Pick a zero-mean slope so the offset recurrence closes. At a
block boundary the weight changes by L*t. Solve the resulting cyclic affine
recurrence, match the transient at t and subtract the ordinary endpoint.
Dividing by B−1 yields the [five terms](blind/ring/round-1.md); the slope
column includes L. Extended Euclid admits units even over composite moduli.
Reject a singular precomputed cycle. If an uncached cycle
cannot be solved, the exact O(n+t) recovery uses the previous-write rule.

There are at most 15 phases. For each, bound the monotone reciprocal drift
at the last n in that residue class (less than 1M units, far below a nibble).
Reject collisions and occupied slots 5 or 15. With M≤2^31−1, even the
uncached bound `(2*(M−1)+4095+2)*M` fits below 2^64. No heap allocation per
coefficient, no source-dependent unbounded search. Preparation uses 88 rows,
1024 low powers and 977 high powers regardless of n or t. Execution never
calls the interpreter. The domain is checked outside the native body.

## Initial transfer and gate 6 plan

The 10fs table bytes (56,968 bytes of rows and powers) independently matched
SHA-256 `41c2c8372350830610f96f5a4aabed5cfb9db6c4fe67972391fbab88791a107e`.
The AOT image is 57,248 bytes with a 256-byte code area and the 24-byte Fold.
One extra RIP-relative LEA supplies a base for five indexed relocations; a
hidden register carries the recovery address. The complete image is fixed in
[cold fixtures](cost/ring.mah). The independent oracle remains outside the
compiler. `just aot-ring-compare <fresh-file> 3` uses the same indirect ABI,
16 alternating pairs of 13 batches, checking every result. Initial source /
witness medians .993 and 1.030 on the board bands but **5.68** for length 4096:
the general recovery path reconstructs coefficients with variable division.

`.zig-cache/ring-profile-v1`, saved Safe compiler `c9b90d1b5dbc`, 12 cold
processes per input. Compilation medians 219–235 µs, derivation 111–119 µs,
coefficient preparation 74–83 µs; 61 tracked allocations. Target <200 µs
median without changing the image. Predict fewer allocator transactions by
sharing a single parse lifetime, and eliminate repeated variable divisions in
coefficient construction (88 cyclic solves, 4,664 row fractions plus 977 high
powers). Reject a change if it alters the image, weakens validation, moves
work to execution, or fails to improve paired costs. Measure the separate
large-length recovery cost too. No warm cache.
## Time to the same code

`just aot-profile <fresh-dir> 3 .zig-cache/ring-profile-v1/baseline ring`,
12 alternating fresh-process pairs per row. Baseline `d2bd05d4` and candidate
`28a9068256b6` (binary SHA prefix); raw `.zig-cache/ring-profile-v2`.
Times in µs, medians [min,max]. The two arguments are supplied only **after**
compilation; none of these is a different specialized program.

| n,t | before | after | paired after/before |
| --- | --- | --- | --- |
| 20000,64 | 217 [205,274] | 181 [166,246] | .856 |
| 80000,16 | 224 [192,296] | 183 [164,213] | .848 |
| 1000000,4096 | 216 [186,426] | 179 [158,240] | .808 |
| 0,1 | 193 [180,214] | 168 [160,237] | .883 |

All 96 complete images and results matched. Shared parse lifetime reduced
tracked allocator transactions from 61 to 7 at a peak cost of 57,248 → 65,534
bytes, excluding stack and executable mappings. The parser and bytecode
validation still run. Derivation is still largest at 99–108 µs. Coefficient
preparation fell from 74–82 to 55–58 µs. Instead of dividing a wide numerator
for every coefficient, divide once for `R=floor((2^128−1)/M)`. Its high limb
underestimates the product quotient by at most one, corrected by subtraction.
For x>0, `floor(x*R/2^64)+1` is exactly the required ceiling: strict downward
error ≤ x/2^64 < 1/M. Handle zero separately. Tests compare to full division,
including even moduli. No cache or new execution obligation.

The matched v2 execution block (`.zig-cache/ring-transfer-v2.txt`) measured
2.152 → 2.230 and 1.977 → 2.055 ns/call (witness → source). The PIC image
remains about 4% behind here. For length 4096, 314 → 1371 ns: the general
fallback still reconstructs dynamic-field invariants and a full row, unlike
the witness with fixed arithmetic constants. This is not parity across all
lengths. The initial cold zero-trip run was 341 ns versus 431 ns in the new
block; paired ratios .77–2.52, no timing claim for a single short call.

## Final verification after review

Two conservative rejections were corrected. Prefix bounds now sum the index
triangle instead of charging the maximum index on every visit (70M slope
accepted, 90M rejected). Extended Euclid replaces a prime-only inverse
candidate; a composite `10007*10009` with invertible cycles now works.
These expand legal variants, not the input contract of the benchmark.

Final candidate `866d459eca6e` vs the original saved compiler, same protocol,
`.zig-cache/ring-profile-v3`, not pooled with v2. All 96 images and results
matched again. Allocations and peak as in v2. Derivation 88–94 µs; preparation
45–46 µs vs 69 µs before. The allocator change lowers transaction count, not
a demonstrated isolated improvement in derivation time.

| n,t | before µs [range] | after µs [range] | paired ratio |
| --- | --- | --- | --- |
| 20000,64 | 175 [150,201] | 154 [126,177] | .869 |
| 80000,16 | 180 [163,224] | 149 [134,252] | .810 |
| 1000000,4096 | 182 [172,211] | 153 [133,173] | .824 |
| 0,1 | 185 [173,235] | 155 [145,178] | .839 |

`.zig-cache/ring-transfer-v3.txt`: witness → AOT, ns/call, 2.113 → 2.152
and 1.956 → 1.994. At length 4096, 302.7 → 853.2 (2.82×). The recovery
address is not in the frozen image; these timings include the revised helper.
Further recovery work needs a separate execution experiment to price keeping
basis data in the image versus rebuilding it. It is not a compile-speed win.

## Tighter budgets and potential JIT use

The initial 200 µs median target is met, not a worst-case guarantee. A 100 µs cap
cannot count on even source derivation, and the table build alone takes most of a 50 µs budget. The executable occupies 57,248 bytes for a checksum that takes only a
few ns on repeated short-length calls. Against the linear control a roughly
155 µs build needs about four 20k-round calls or one 80k-round call to pay for
itself, ignoring the control's own preparation. This does not price a JIT.

A future trace could maintain only the weighted sum if it proves aliasing,
exact numeric semantics and the absence of effectful reads. The full transform
also requires the initialization, phase, trip and carry proofs and either a
private table or reconstruction on exit. Guard inputs, bindings and array
identity before effects; after an observable write resume at the right round,
not from entry. Optional grammar search can be skipped; correctness checks
cannot. Observation cannot establish purity. Unknowns include table retention,
side exits, recovery cost and reuse across lengths. No JIT pass or simulation.
