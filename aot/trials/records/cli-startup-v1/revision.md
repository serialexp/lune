# Startup — private revisions

Following `3600fb40`, three fresh requests, six consumed total. Original
prompt plus only each entrant's pinned evidence or (Neon) contract rejection.
Full responses reviewed before extraction: no outside-context indication.
Models in revision-rows.tsv. All three assembly files accepted unchanged,
same seed, CPU 3, sandbox and five-process protocol as first.md. All 64
regions matched expected output and status, zero warm or cold JIT losses.
Private `../cli-startup-v1-trial-runs/{claude,codex,agy}-r2/`.

Claude predicates the second byte's address on a signed test of the first;
zeroed upper bits keep the selected offset 0 or 1. A failed same-width run
returns to the sticky DFA at a scalar boundary. Restricted continuation
bitsets constrain E0/ED/F0/F4. Codex keeps flags live to distinguish zero
from high bytes and loops over successive same-width leads. Its 56 B
message is inside `.text` after a return, not an extra code path. Neon uses
bytewise tests and conditional bounds, no vector overread. All keep retry
state across the callback with three saved registers, preserve stack
alignment and confine write and exit to Linux glue.

| Entry | text / other / ELF B | no args / ASCII 32768 / valid / invalid ns | valid warm/cold µs | invalid warm/cold µs | vs first | vs own |
|---|---:|---:|---:|---:|---:|---:|
| Claude |1762 / 2136 / 4616|141 / 4378 / 2485 / 1994|85 / 141|108 / 144|20/35/9|34/9/21|
| Codex |544 / 0 / 1160|91 / 3977 / 1463 / 1172|81 / 122|113 / 196|23/22/19|34/5/25|
| Neon |571 / 56 / 1312|120 / 6943 / 2986 / 2374|112 / 142|144 / 166|n/a|33/16/15|

Holdouts: 196608 B peak, 1/2 strace totals. Each comparison uses 16
alternating pairs; faster/slower/split requires both order medians agree,
otherwise split (including zero). SMT sibling busy medians 0.8167–1.0.
Neon's rejected first was not run. Claude gained 2649.5 ns on 32 KiB ASCII
but lost 290.5 ns on valid holdout vs first. Codex gained 926.5 ns on valid
holdout; ASCII order reversed. No universal win. Keep both accepted rounds
for the separate numbered synthesis; no third revisions.
