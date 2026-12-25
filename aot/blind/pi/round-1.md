# Pi v1 — first submissions, 2026-12-25

[Packet](TASK.md) · [non-competing operator](reference/README.md). One fresh
request each; all attempts sealed before feedback. No repair. Private archive
`~/Projects/pi-v1-trial-runs/<provider>-r1/` contains prompts, metadata and,
for completed answers, original response, extracted C, score-1 through score-5
and acceptance pin. `operator/measure.mah` rotates the starting entrant across
five passes of `just --no-deps trial-score pi-v1` using the already tested
CLI and pinned judge object; `operator/report.mah` recomputes raw scores.
Same CPU 3, seed, GCC 13.3.0, flags and judge as the operator. All three
passed unchanged, with stable disassembly. Median [range] of five process
medians, each 13 whole calls, thread CPU ns/term. Not paired across entrants.

| Route | SHA-256 prefix | 50k | 5M |
|---|---|---:|---:|
| Claude | cefe37064c4a | .42840 [.42480,.43782] | .22055 [.21877,.22156] |
| Antigravity | f2fc3c03c848 | .26910 [.24164,.28974] | .26590 [.23588,.30016] |
| Grok | 3461dfe90256 | .40978 [.40596,.41218] | .40849 [.40627,.41298] |
| Codex | no validated response | — | — |

Claude Code 2.1.354 reported Opus 5.5. Antigravity 1.6.4 did not identify a
model and lacks verified memory isolation. Grok 1.0.106 reported 4.7; its
unprompted closing reference to “working rules” leaves prior context uncertain.
Treat these last two as non-blind for independence claims. No tool actions
observed in accepted streams. Codex CLI 0.172.0 recorded `invalid or failed
response`; the filter did not retain an accepted source or establish a cause.
No retry, no baseline to revise. `blind` in the score records denotes the
invitation route, not a guarantee of model isolation.

## Source and object audit

**Grok** uses four `vdivpd` per 16 terms, followed by ordered scalar adds and
subtracts, then scalar pairs and an optional positive term. Denominators are
exact integers and negating a rounded positive quotient is exact. No change
to the source addition order. No imports or stack spills in the loop.

**Common grid argument.** For every prefix of length at least two, the exact
alternating sum lies between 2/3 and 13/15. Even charging 2^-52 absolute
error for each division and addition for 50M terms gives less than 2.3e-8.
This bound closes inductively: the first term is exact and each subsequent
pre-round sum is inside (0.5,1), so the error budget is conservative. Thus
one step is an integer translation in units of 2^-53 unless the rounded
quotient is exactly halfway between grid points. Then parity matters. Both
submissions below detect ties and replay in order rather than guessing.

**Claude** divides 2^53 by positive odd denominators (exact power-of-two
rescaling of rounded reciprocal), uses `vroundpd`, checks the exact residual
against ±0.5 and redoes the whole affected block of up to 1024 terms. The
residual subtraction is exact by Sterbenz. Paired integer differences are
nonnegative by monotonicity. Even the sum of all independently rounded pairs
is below 2^53 grid units by the same alternating-series error bound. Lane and
horizontal integer-valued FP sums are therefore exact. A signed 64-bit total
is ample. The first +1 is exact even though it is the upper grid endpoint.

**Antigravity** starts from the exact rounded two-term prefix and uses one
`vdivpd` per eight terms. The product of two signed denominators need not be
exact. Product, division and multiply nevertheless give reciprocal estimate
`y` with relative error below 2^-50 (three normal roundings). For `d` under
2^27, `d*y` needs at most 80 significant bits; cancellation in `1-d*y`
leaves at most 31, so the first fused residual `e` is exact. The second
FMA rounds `(1-e²)/d` once. For `2^p < |d| < 2^(p+1)` a nearby midpoint is
an odd integer times 2^(-p-54). Its relative distance from `1/d` is at least
2^(-p-54) by integer separation, much larger than 2^-100. Thus the quotient
rounds correctly. Adding it to 0.75 and to its successor stays in the grid;
the rounded encodings differ by one except on ties (zero or two). `vptest`
checks the XOR low bits, `vpaddq` accumulates biased encodings modulo 2^64,
and unsigned bias removal restores the correct sum bits. The cold local call
flushes and folds eight terms in order. GCC folded the small scalar loop for
n < 10; the source contains no prerecorded answer table. No external calls.
