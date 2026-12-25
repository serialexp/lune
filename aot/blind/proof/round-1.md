# Grid proof v1 — independent attempts

All four initial requests sealed before any feedback. [Contract and operator
comparison](README.md). Five process medians per accepted entry, alternating
starting order, CPU 3, same private seed, 13 calls per size. ns/term, median
[min,max]. These are stage timings, not measured compiler savings.

| Entry | Source SHA-256 prefix | 5M | 50M |
|---|---|---:|---:|
| Claude | f403a02d6769 | .22328 [.22232,.22586] | .22497 [.22325,.23175] |
| Antigravity | eba6ce4ce9d6 | .33719 [.26288,.42722] | .35096 [.29153,.39807] |
| Codex | response validation failed | — | — |
| Grok | 1800 s timeout | — | — |

The last two received only a fixed failure category in their authorized
second request. No first-round retries. Fresh CLI profiles are not proof of
memory isolation, particularly for Antigravity and Grok. No tool activity
reported in accepted streams. Raw evidence: `~/Projects/grid-proof-v1-trial-runs/`.

## What the entries avoided

Claude uses exact packed divisions and two adjacent grid probes. The key is
to **stop tracking the sum**. The even-probe translations alternate with
nonincreasing magnitude, so the first positive step bounds the maximum and
the first pair bounds the minimum from that pair onward. Allow for 256 unit
corrections plus clearance for detection of the rejecting 257th. Guard the
probe positions too. Otherwise use the literal recurrence. In the interior,
only the parity of the prefix matters for the next halfway tie. XOR ordinary
translations, advancing exact parity lane by lane only in flagged blocks.
The object contains packed divides, comparisons and XOR, no calls.

Antigravity uses a literal prefix and a monotonicity check before groups of
pairs. It keeps the sum in integer grid units and tracks approximate reciprocals
with extrapolation and fused Newton updates, falling back near half steps.
Its object includes packed FMAs, divides, stack traffic and internal calls.
The stated rounding bounds and range checks need independent proof before any
port: in particular a 64-term replay calls four exact 16-term helpers before
retesting the margin. Passing the seeded suite is not a universal proof.
Neither entry uses dynamic allocation or transfers work to the runtime kernel.
