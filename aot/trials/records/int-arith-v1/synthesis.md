# Tagged arithmetic — separate synthesis

After 9141c5be, one fresh Claude default session received all three accepted
entries numbered, including both firsts. Private ../int-arith-v1-trial-runs/
identity.mah, synthesis-inputs.json and synthesis/. Verified prompt and route,
no provider names, ranks, seed, judge or operator solution in feedback. No
indication of tools or outside context. Seven requests consumed; no retries.

Unchanged GNU assembly, register-only direct dispatch, no imports, tables,
control writes or syscalls, 1966 B text and zero other allocated bytes.
Checked the AND/OR tag split, dual zero/−1 guard, sentinel disambiguation,
left-first scalar FP, and MOD's tiny integer, explicit exact FMA residual,
128/64 DIV, reciprocal and squaring paths. The power-of-two shortcut tests
all finite nonzero divisor significands at normalized gaps ≥64, not a fixed
argument. At an odd divisor with b bits, initial K ≤60 ensures k0 ≤ b−1:
the high limb is < divisor (odd ≥3), or zero for negative k0. Each shifted
square is below m·2^64; the final multiply uses a 53-bit mantissa shifted by
10 against a residue below 2m. Caller arithmetic never contracts.
Same CPU 3 and protocol as first.md. All 82 regions matched, no warm/cold JIT
losses; 48–84 / 65–112 µs, 17152–17920 B ELF, 196608 B peak, 3–4 syscalls.
Mixed 701 ns/batch and 67/112 µs, huge-mod 3577 ns, gap=2097 821 ns.

| Baseline | faster/slower/split | mixed Δ ns | huge-mod Δ ns |
|---|---:|---:|---:|
| Claude R2 |59/4/19|−16|−70|
| Neon R1 |43/12/27|+9.5|−1428|
| Operator |47/21/14|−301|−58624.5|
| Claude R1 |49/12/21|−10|+281|

16 alternating pairs against every accepted submission including both latest
valid entries; require agreement of both order medians. SMT sibling medians
zero. Not uniformly faster: retain Neon mixed and Claude R1 huge-mod results.
No compiler admission.
