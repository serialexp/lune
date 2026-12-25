# Pi v1 — operator reference (out of competition)

Frozen before invitations, 2026-12-25. [Packet](../TASK.md) · [entry.S](entry.S)
· [literal C control](../control/entry.c) · [judge](../judge.zig).

The unit is one call of the numeric function in `bench/pi_leibniz.lua`, not
argument parsing, text formatting or VM startup. The unsigned range includes
zero, the board input and the default; it does not license treating arbitrary
`tonumber` results as bounded integers. A compiler would need to establish
that separately. The packet compares all 64 result bits, not just 15 printed
digits. No use of fixed scoring inputs, prerecorded sums or cross-call state.

## Why the lanes can run ahead

At block `b`, lane `i` holds `8b + 2i + 1` and the numerator is `(-1)^i`.
The four initial odd integers and every increment by eight are exact in
binary64, even the unused next block (at most 100,000,007). This gives exactly
the source operands for `k = 4b + i`, since the sign returns to +1 every
four terms. Packed division rounds each lane independently under the same
MXCSR as the scalar operation. Extraction and unpacking only copy bits.

Starting at +0, four scalar additions consume lanes 0, 1, 2, 3 in order.
Induction on the number consumed gives the source sum after every addition;
there are no partial sums to reassociate. The unsigned shift counts complete
blocks; the low two bits select an ordered prefix of the next block. Extra
divisions have finite normal operands and results and can only affect allowed
sticky flags. Multiplication by four also preserves +0 at zero trips.

The loop uses constant register space and one packed division per four terms,
rounded up. It needs neither dynamic allocation nor per-term memory traffic.
The hypothesis is that independent division work can overlap the ordered
addition chain. It is not a claim that this chain is a universal lower bound.
## Paired measurement

`just trial-pair pi-v1` on CPU 3 of the Ryzen 9 9900X, GCC 13.3.0,
x86-64-v3, same private seed and judge. A = C, B = assembly. Each block
alternates 16 pairs starting in the stated order, no exclusions. Thread CPU
ns/term: median [range] of process medians (13 calls each), and median of
within-pair A/B. Both sizes favored B in all 16 pairs of each block.

| Start | Terms | A | B | A/B |
|---|---:|---:|---:|---:|
| AB | 50k | .7817 [.7773,.8139] | .3960 [.3927,.4100] | 1.977 |
| AB | 5M | .7852 [.7802,.8025] | .3965 [.3929,.4078] | 1.981 |
| BA | 50k | .7877 [.7735,.8019] | .3973 [.3935,.4114] | 1.972 |
| BA | 5M | .7865 [.7776,.7999] | .3976 [.3929,.4069] | 1.983 |

SMT sibling 15 median busy 58% / 40% respectively (not isolated). The
object listings agree across blocks. A uses scalar conversion, an exact
FMA for the denominator, sign XOR, scalar divide and add. B's 42-byte loop
at +0x40 contains 11 instructions including the back edge, with only
caller-saved registers, no calls and no memory accesses. The comparison
changes several things together; it does not isolate divider throughput.

Private `~/Projects/pi-v1-trial-runs/operator/{ab,ba}.json` and `read.mah`;
source SHA-256 prefixes A `97ca94ed7a8a`, B `4dcc2f1ac78f`, judge source
`b37f78e686bd`, judge object `7f35ac8ec20d`. `just trial-test` runs both
through the same judge including all tails and the 50M limit. Tier 0 printed
3.14157265358978, 3.14159245358978 and 3.14159263359025 at 50k, 5M and 50M.
