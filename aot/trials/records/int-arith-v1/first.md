# Tagged arithmetic — first round

Freeze f841d5e8, process replay 0c288a85. Three fresh requests; no retries.
Reconstructed the exact prompts and checked route arguments and responses.
No tool activity or outside context apparent. Neon used the masked --no-server
route; the requested model was not independently reported. Private archive
../int-arith-v1-trial-runs/{claude,codex,agy}-r1, own, local.6w61DMcN seed,
audit/score/native/inspect/object/summarize/ranges/seal helpers. No admission.

- Claude C: unsigned wrap, ordered scalar add/multiply, guarded integer IDIV.
  Explicit FMA computes an exact residual inside MOD, not a contraction of
  caller operations. For rounded quotients below 2^53, truncation can only
  overshoot by one, repaired before the sign adjustment. Larger quotients
  use odd-divisor reduction, 128/64 DIV chunks or five squarings. The nonzero
  divisor and 2045 exponent cap guard CTZ and the initial shift. One local
  call with RBX saved and 16 bytes of scratch. No external references.
- Codex assembly: rejected by the isolated oracle. Equal biased exponent
  does not imply subnormal significands differ by less than the divisor:
  payload 2 modulo payload 1 returned 1, expected 0. No repair or accepted
  timings. Only the fixed correctness rejection enters the private revision.
- Neon assembly: checked the eight-way read-only dispatch, AND/OR tag split,
  zero and −1 guard, blended conversions, normalization of both subnormals,
  reduced high limbs before DIV and bounded reciprocal-based reduction.
  No stack writes or calls. Both accepted objects use v3, no control-word
  changes, mutable data, imports or syscalls.

CPU 3, same seed. Five processes × 13 thread CPU samples per batch; first
checks in arrival order, then rotated. Separate three warm/cold pairs per
region, RSS, stripped image and strace. Ranges in each *-regions.tsv;
unpaired medians are not rankings.
| Entry | text / allocated other B | mixed batch ns | mixed warm/cold µs | mixed ELF B | huge-mod ns |
|---|---:|---:|---:|---:|---:|
| Operator |493 / 0|1002|64/82|16384|62246|
| Claude |1999 / 172|712|102/169|18288|3296|
| Neon |1868 / 80|711|82/200|17976|5010|

All three matched 82/82 processes with no warm or cold median JIT losses,
196608 B peak and 3–4 system calls. Mixed cold spreads of 30000 and 112000 ns
for the entrants preclude a cold ranking. Only each entrant's own accepted
source, disassembly and per-region numeric scores enter its feedback.
