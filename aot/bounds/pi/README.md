# Pi v1 — how much order is unavoidable?

2026-12-25 · [contract](../../blind/pi/TASK.md) · [operator](../../blind/pi/reference/README.md)
· [first round](../../blind/pi/round-1.md) · [revisions](../../blind/pi/round-2.md)
· [rejected synthesis](../../blind/pi/synthesis.md)

**The scalar add chain is not a lower bound.** Round two left a choice
between detecting ties online and approximating terms with guarded recovery.
A third option is to certify the exceptions once. This is a post-trial
witness, not a blind entrant. It uses no table of sums or answers for n.

## What can be proved

For unrestricted implementations the output must depend on n: even adjacent
prefixes differ (the last term is larger than 10^-8, rounding error is less
than 10^-15). The finite input range and the permission to change algorithms
make that weak. Neither one division per term nor a linear-time lower bound
follows. We have no proof of global optimality.

In the [fixed grid](../../blind/pi/round-1.md#source-and-object-audit) after
two terms, let B be the bits of 0.75 and `q` the signed rounded reciprocal.
`bits(0.75 + q) - B` is the integer update unless the addition is halfway
and the running parity disagrees. Across k=2..49,999,999 there are **102**
halfway additions. Exactly **46** need a correction with an even bias, 56
with odd bias. At a tie the two translations differ by one grid unit, and
exactly one is correct. Each nonzero change in the prefix error is necessary
if representing that error as a sum of unit steps at term boundaries: take
first differences to recover the unique coefficients. This does not bound
compressed encodings, coalescing across a block, or other algorithms.

`just trial-pi-bounds` scans once in strict Zig, O(n) time, fixed storage,
no heap or per-term I/O. It compares both bias parities and the ordered sum,
checks that changes occur only on ties and match the embedded assembly data
including signs and sentinel. For example k=6 needs +1; the final net is −18.
`just trial-test` additionally checks the actual assembly with the frozen
sandbox, including zero, all tail lengths, scored sizes and the upper limit.

## Exact minimum in a restricted grammar

Choose two or four binary64 lanes, one through eight live denominator vectors
and either parity of bias: 32 plans. Each vector requires one signed stride
update, one packed division, one biased addition and one integer accumulation;
loop control is decrement and branch. These are distinct opcodes by definition
of this direct-division grammar. No reassociation of real-valued terms. The
objective is steady-state instructions/term, then number of unit corrections
for a per-term translation valid at every prefix. Setup, tail and correction
costs are outside the first objective but **inside** the measured call.

[Enumeration](search.zig) compares integer cross-products. `(4u+2)/(wu)`
decreases strictly with width w and unroll u; the unique minimum after the
parity tiebreak is **34 instructions / 32 terms**, even bias. Eight is a
search limit, not an architectural maximum. The [witness](entry.S) advances
eight disjoint signed vectors by ±64. Packed additions, horizontal reduction
and subtraction of the repeated bias all wrap mod 2^64. The first two terms
are folded, corrections apply only for k below the vector endpoint, and the
remaining even-start tail is literal. Short calls use the scalar path only.

A conditional resource floor in cycles/term for this body is at least
`max(Tdiv/4, Lacc/4, Lden/32, 34/(32*F))`, with reciprocal packed divide
throughput Tdiv, dependent packed integer-add latency Lacc, denominator-add
latency Lden and sustained instruction delivery ceiling F. No calibrated
Zen 5 values for all these forms here; do not turn shared-host ns into cycles
or call the gap to that floor measured. Batch inversion and polynomial blocks
are outside this grammar. The preparation scan is real work, not free JIT
specialization; it must be charged before considering a compiler policy.

## Measurement

Ryzen 9 9900X CPU 3, same `pi-v1` seed, judge and toolchain. Compare the
fastest observed revision and the strong long-input R1 separately. Each row
is 16 alternating pairs beginning with the indicated arm, medians of 13-call
process medians in thread CPU ns/term. No exclusions. G = grid, C = comparator.

| Comparator | Start | 50k C → G | 5M C → G | Median sibling busy |
|---|---|---:|---:|---:|
| Antigravity R2 | C | .25948 → .19967 | .20760 → .19732 | 84% |
| Antigravity R2 | G | .26239 → .20127 | .21046 → .19829 | 100% |
| Claude R1 | C | .43301 → .20098 | .22380 → .19947 | 24% |
| Claude R1 | G | .43040 → .20048 | .22280 → .19827 | 96% |

G was faster in all 16 pairs at each size in each block. Against Antigravity
R2 the 5M paired G/C median was .954 [.897,.986] and .944 [.933,.980]
respectively. No claim about a single causal instruction. Private archive
`~/Projects/pi-v1-trial-runs/{grid-agy,agy-grid,grid-claude,claude-grid}.json`,
source `7eef4b1664af`. Replay with `zig-out/bin/mahina
../pi-v1-trial-runs/operator/report.mah grid-agy.json agy-grid.json
grid-claude.json claude-grid.json` from the project root.
