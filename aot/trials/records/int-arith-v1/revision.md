# Tagged arithmetic — private revisions

After 2f381333 three fresh private requests, six attempts consumed, no retries.
Checked exact prompts: Claude and Neon received their own source, listing and
per-region callable/process numbers; Codex only the fixed failure category.
Same archive, CPU 3, seed, flags and protocol as first.md. Results in
*-r2-regions.tsv; all pairs use 16 alternating AB/BA trials and require both
order medians to agree. Zero or disagreement counts as split. Paired results
also cover each accepted first round against the assembly control.

- Codex: rejected by the isolated oracle again. This time the subnormal
  result pack right-shifts by 1−ey even when ey=2 requires a left shift.
  Neither failed attempt supplies measurements or synthesis inputs.
- Claude: register halves under a GNU symbol label; SysV maps both INTEGER
  eightbytes identically in the Zig and assembly callers. No C caller or LTO.
  Checked AND-tag classification, sentinel, 62-bit chunks, nonzero divisor,
  and 3–5 squarings with bounded initial shifts. Contrary to the prediction,
  GCC emits a local call to mod_slow, 8-byte adjustment and five saved GPRs.
- Neon: masked --no-server route, process exit 3 after 12m05s; archived
  provider-failed category and transcript digest, no accepted response or
  tool stream to inspect. Retain R1. No retry or route substitution.

No indication of outside context or tools in the two returned submissions.
Claude R2 matched 82/82, no JIT process losses. Five callable processes,
three process pairs, 2659 B text + 192 B allocated other, 18216–18976 B ELF,
196608 B peak, 3–4 syscalls. Mixed 721 ns, 69/89 µs warm/cold. Huge-mod
3647 ns. The paired huge-mod regression against R1 was 360.5 ns; the mixed
reduction was 10 ns. The revision is not uniformly faster.

| New vs old | faster/slower/split | mixed Δ ns | huge-mod Δ ns |
|---|---:|---:|---:|
| Claude R1 vs operator |31/32/19|−290.5|−58811|
| Neon R1 vs operator |35/32/15|−311|−57226|
| Claude R2 vs operator |38/30/14|−300|−58649.5|
| Claude R2 vs Claude R1 |36/15/31|−10|+360.5|

SMT sibling median zero in all blocks. Three distinct accepted submissions
from two independent providers qualify for separate synthesis.
