# Tagged conversion — separate synthesis

After 73a3d593, four distinct accepted C entries, including both valid
firsts, went to one fresh Claude default session, numbered without identity,
rank, seed or judge. Input checks: ../cli-number-v1-trial-runs/identity.mah
and synthesis-inputs.json. No indications of outside context or tools.
Seven attempts consumed, no retries. No compiler admission.

Accepted unchanged. The factored conversion and exact midpoint path from
Codex R2 now have separate decimal, hex and explicit-base front ends. The
overlapping tail load at end−32 requires ≥16 bytes left and ≥16 preceding;
end−16 likewise has a consumed prefix. Zero scanning first proves 32 readable
bytes. Narrow loads and scalar tails cover the rest. Internal calls only,
maximum explicit stack subtraction 1320 B, no control writes or syscalls.
7654 B text + 1952 B allocated other. Same protocol as first.md, all 56
regions matched and no warm/cold JIT median losses. Mixed 1733 ns/batch,
89/114 µs warm/cold, 196608 B peak, 22984 B ELF, three syscalls. Precision=900
8406 ns/batch, 296/320 µs, 520192 B peak, four calls.

| Compared with | faster/slower/split | paired mixed Δ ns | paired precision=900 Δ ns |
|---|---:|---:|---:|
| Claude R1 |46/7/3|−671|+606|
| Codex R2 |37/4/15|−275|−921.5|
| Neon R2 |37/15/4|−310.5|−8947.5|
| Operator |53/0/3|−16330|−99026.5|

16 alternating pairs each, both order medians required, SMT sibling median
zero. Not a universal win; Claude's long fractional cases and Codex's smaller
image remain relevant. Controlled swaps and finite bounds follow separately.
