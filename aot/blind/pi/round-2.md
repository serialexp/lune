# Pi v1 — private revisions, 2026-12-25

[Round one and grid proof](round-1.md). Each of the three accepted sources
was pinned and sent back only to its own provider in a new session with the
packet, disassembly and five-run summary. Same isolation caveats. Grok timed
out at 30 minutes; retain R1. Codex had no validated answer. No repairs or
retries. Both returned C files passed unchanged with stable disassembly.

Five rotating runs, ns/term as before, median [range]:

| Revision | SHA-256 prefix | 50k | 5M |
|---|---|---:|---:|
| Claude | 000c14228936 | .35004 [.33924,.36188] | .34734 [.34002,.35346] |
| Antigravity | e98182ef6e6d | .26790 [.26510,.27270] | .21471 [.21275,.21946] |

`just trial-pair pi-v1` under the same conditions, compile once per arm,
16 alternating AB/BA pairs, all retained. R1 → R2 median of process medians,
median paired R2/R1 [range], R2 wins. Median sibling busy 100% in both
blocks. These are shared-host results, not isolated cycle costs.

| Provider | Terms | ns/term | Ratio | Wins |
|---|---:|---:|---:|---:|
| Claude | 50k | .45315 → .35447 | .779 [.752,.813] | 16 |
| Claude | 5M | .23363 → .34582 | 1.477 [1.449,1.542] | 0 |
| Antigravity | 50k | .30797 → .27362 | .891 [.769,1.061] | 15 |
| Antigravity | 5M | .29593 → .21636 | .737 [.709,.855] | 16 |

Claude trades off the two objectives. Do not choose its R1 at one size and
R2 at another. Use the latest valid entries for synthesis comparisons. Private
archive as before, `<provider>-r2/` and `<provider>-revision.json`.

## Why the guarded estimates work

**Claude.** After 1024 terms the object uses `vrcpps` on a float product of
four denominators, one Newton step and a cubic residual correction. All
products and reciprocals are normal even in binary32. Assuming the specified
1.5·2^-12 reciprocal error, including float conversion leaves relative error
below 2^-11. Squaring then cubing leaves less than 2^-65 before rounding
allowances. More precisely, in units u = 2^-53, the first fused update leaves
error below 2^-22 + 2u. Rounding its new residual and `e + e²` contributes
less than .001u to the correction; the last fused update costs at most u.
One of the two rounded pair products cancels algebraically. The other, the
full product, scaled pair multiply and final fused numerator each cost at
most u to first order. Including the reference division and cross terms,
error in grid units is below 7/d. The squared distance guard uses 8/d_min
margin (threshold rounding below 10^-15, spare margin at least 10^-8).
Rejected chunks use exact divisions and replay ties; no approximated term
is used in an ambiguous rounding decision.

**Antigravity.** The first 8192 terms after the prefix and cold recoveries
extend R1's fused correction to four denominators. Shared factors cancel;
the initial relative error is still below 2^-50. The next stage (k from
8194 to 262145) retains 12 fractional bits per grid step. GCC contracts the
last multiply and bias addition. The uncancelled product, division and
multiply errors plus the reference division cost at most 5.01u/d, hence
less than 1.26 fine units for d > 2^14. Adding half a fine unit of rounding
still leaves error below two. The offset 2050 and low-bit mask reject the
four residues around the half boundary. Bias ± reciprocal stays strictly
in the intended binade. Exact recovery uses the first stage.

For complete 128-term blocks from k=262146, let D be the central denominator,
|t| ≤ H=127 and A=2^77. The cubic replaces t⁴ in the reciprocal expansion by
H²t²−H⁴/8. The omitted error is at most
`A/D · ((H/D)^4/8 + (H/D)^5/(1-H/D)) < 126` fine units (D > 2^19).
The constant uses a fused residual to recover the low reciprocal bits;
allow one unit for truncating each part, since `A*r` need not be integral
at the largest D.
The nonconstant polynomial and differences use the 2^52 rounding trick:
absolute sums of monomials at the starts are below 2^47, 2^44, 2^31 and
2^18 respectively. Even allowing 32u per path before integer rounding,
weighting by 1, 15, 105 and 455 costs under 2 extra units. Integer rounding
itself costs at most (1+15+105+455)/2 = 288. Allow 4 for the split constant
and 32 for the rounded source quotient. This totals under 452, inside the
1024-unit guard. No signed conversion approaches 2^63; packed sums wrap
modulo 2^64. The listing uses shifts, integer adds and unsigned minima;
uncertain blocks call local exact helpers, and the scalar tail starts even.
