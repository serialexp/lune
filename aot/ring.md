# Private cyclic overwrites feeding an affine carry

[Source](../bench/loop_ring.lua) · [frozen contract](blind/ring/TASK.md) ·
[measured independent witness](bounds/ring/README.md) · [operator algebra](blind/ring/reference/README.md)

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
column includes L. Fermat powers are only candidates: verify each inverse by
multiplication. Reject a singular precomputed cycle. If an uncached cycle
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
