# Codec v1 — private feedback round, 2026-12-23

Each CLI received the unchanged packet, its own accepted source, its own
object disassembly and five-run timing summaries. No rankings or external
suggestions. Codex used `codex-02`, not the extra C submission. All three
returned sources passed unchanged. Grok timed out at 30 minutes; the saved
session contained no assistant answer. No retry, repair or synthesis.

## Same-host comparisons

Ryzen 9 9900X, CPU 3, original seed, same GCC and judge as [round one](round-1.md).
Initial separately compiled batches were noisy, so `paired.py` compiles once
and runs old/new back to back, alternating order. Two blocks of 16 pairs per
entrant, second block in reverse entrant order under lighter load. Each cell
is baseline → revision, ns per call at 1M calls, median of 16 process medians
(13 batches each). Callable sums the decode and encode medians per process.
Sibling busy is the median across the 32 processes per row. No samples dropped.

| Block | Entrant | Sibling busy | Callable | Round trip | Revised round faster |
| --- | --- | ---: | ---: | ---: | ---: |
| A | Claude | 90% | 3.103 → 3.090 | 3.191 → 2.571 | 15/16 |
| A | Antigravity | 92% | 3.294 → 2.580 | 3.550 → 2.820 | 16/16 |
| A | Codex | 100% | 3.228 → 3.030 | 2.380 → 2.644 | 2/16 |
| B | Codex | 36% | 1.770 → 1.592 | 1.777 → 1.403 | 16/16 |
| B | Antigravity | 17% | 1.773 → 1.567 | 2.181 → 1.599 | 15/16 |
| B | Claude | 45% | 1.857 → 2.034 | 2.232 → 1.660 | 15/16 |

At 50k calls, block B round-trip medians were 1.745 → 1.355 (Codex),
2.130 → 1.562 (Antigravity) and 2.219 → 1.548 (Claude). The Codex reversal
also appears at 50k in block A (2.125 → 2.616). The blocks are observational:
SMT activity, frequency and scheduling varied. Don't infer causality, compare
absolute times across entrants as if conditions were identical, or generalize
from these ten-word inputs to the entire language.

## What changed

- **Claude** retained C, specialized the ten-word callable path, changed the
  vector comparison and used `((x+1)*2305842993) >> 61` for the quotient of
  an unsigned word by 1000000007. The product fits u64; `2^61 - 2305842993*p`
  is 72793001. At each multiple `q*p` with `q <= 4`, adding one compensates
  for the reciprocal's rounding error; at the preceding word it cannot
  overshoot. The round trip improved, but the callable change was mixed.
- **Antigravity** switched from C to assembly, combined size checks, used an
  8+32-byte payload split for the round trip and BMI2 `mulx` for the checksum.
  Both scores improved in both blocks. No single change was isolated.
- **Codex** rescheduled the callable code and moved the reciprocal multiply
  off the checksum dependency chain. Callable time decreased in both blocks;
  the round-trip tradeoff merits a controlled contention experiment.

Private archive under `~/Projects/codec-trial-runs/`: `claude-2l9jva78`
(`96c68d2352`), `agy-3h2kfs8v` (`ed39a36f16`), `codex-_s8yjc9f`
(`52b840976a`), `grok-s75vaxr0` (timeout). `pairs.json` and `pairs-b.json`
contain raw measurements and disassembly. CLI model identity and isolation
limitations from round one still apply, particularly Antigravity memory.
