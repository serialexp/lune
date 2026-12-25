# Grid proof v1 — private revisions

[Round one](round-1.md). One fresh private request each. Claude and Antigravity
received only their own source, listing and five-run timing summary. Codex
and Grok received only their failure category in addition to the packet. No
provider saw another submission. Same isolation limitations as round one.

| Entry | Source SHA-256 prefix | 5M ns/term | 50M ns/term |
|---|---|---:|---:|
| Claude | a4fa607f40ef | .24608 [.22906,.26844] | .26350 [.22909,.26908] |
| Antigravity | 4c188e0a7006 | .31072 [.28726,.45860] | .27982 [.27654,.30082] |
| Grok | a4e3dad89cef | 2.63294 [2.38919,2.65979] | 2.58306 [2.32344,2.64294] |
| Codex | response validation failed | — | — |

Five process medians [min,max], CPU 3, same judge object and seed. Claude and
Antigravity rotated order; Grok finished later, measured separately. Each
accepted object had only internal calls and passed the full certificate suite.
No first-round Grok baseline. Archive: `~/Projects/grid-proof-v1-trial-runs`.

| 16 alternating pairs, revision / original | 5M median (wins) | 50M median (wins) | Median sibling busy |
|---|---:|---:|---:|
| Claude | 1.15266 (1) | 1.13662 (1) | 100% |
| Antigravity | .96597 (11) | .86669 (15) | 98% |

Claude used a fourth-order reciprocal update over six independent vectors
and a guarded residual test with exact replay. The division-based first entry
remains faster in these blocks. Antigravity computed neighboring values from
one reciprocal, accumulated clean blocks and latched the binade check. Its
5M ratios span .844–1.264; do not treat this as a stable improvement. Check
error envelopes and the latched range invariant independently before transfer.
Grok used exact scalar divisions, a dependent sum and bit tests for halfway
values including subnormals. It avoids a bias add on ordinary steps but not
the serial dependence. No result here establishes universal correctness or
measures the AOT compiler itself.

Both rounds sealed. All five judged sources were included in the separate
synthesis manifest, in order Antigravity R2, Claude R1, Grok R2, Antigravity
R1, Claude R2. Only numbers, not these identities, cross into the request.
