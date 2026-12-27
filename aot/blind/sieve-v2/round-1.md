# Sieve v2 — first round, 2026-12-26

[Protocol and baseline](README.md) · `feb9b8c6`. One session per eligible
route. Both archived prompts match the two packet files. No repairs, retries,
private revisions or synthesis. No change to the live VM or source compiler.

- Claude Opus 5.6, CLI 2.1.354: 125 practice calls in 21m22s, not 125 provider
  sessions. Accepted `873da66273d8`. Final check digest, extracted source,
  five identical disassemblies and pin agree. No outside context observed.
- Codex CLI 0.172.0: response validation failed after 23s. No qualifying
  source. The retained category cannot distinguish a provider error from
  an event the parser did not understand. Not a Zig compilation result.
- Antigravity and Grok: not launched in this initial block. See the follow-up below.

## What was measured

The submitted program constructs a compressed primality index at compile time.
It does not store an answer per n or recognize the timed inputs. Its immutable
bitmaps, rank metadata and divisibility patterns are generated from the domain
by the submitted source, not cached calls. This is legal under the packet's
mathematical table allowance. It is **not** evidence for cheap compilation,
uncached queries over larger domains, or a compiler optimization already made.

Up to 4224 it uses a bitmap and prefix popcount. Above that it locates n among
odd numbers surviving a fixed set of small prime filters. Every composite
survivor has exactly two prime factors since 163³ exceeds the domain. The
build removes these products from the stream of primality bits. Runtime
sieves a local 256-odd window using 32 pattern loads and eight single-hit
masks, adjusts the nearest survivor checkpoint, then combines a second rank
checkpoint with a masked popcount. For odd moduli q ≤ 323 the residue formula
has a half-unit margin: rounding the fixed multiplier and dropping 16 low bits
costs at most 323 × (7812 / 2³³ + 1 / 2¹⁶) < 0.006. A pattern has q+31 bytes
for 32-byte loads at offsets 0..q−1. The one-bit and prefix masks similarly
provide the final 31 bytes. Counts and positions fit u32.

The x86-64-v3 object has one input split and one local OR helper. AVX2
multiply-high and shuffle/popcount sequences, no external references or
mutable state. Four read-only sections total 65,318 bytes; including 96 bytes
of unwind data gives 65,414, under 65,536. Text 1,254 bytes, three saved
registers on entry plus helper call and frame save. Independently verified
**all 3,999,999 inputs** against fresh segmented marks in a separate isolated
probe. Its first build lowered initialization to a forbidden memset import;
only the operator probe changed to volatile stores. Entrant bytes unchanged.

## Scores

`~/Projects/sieve-v2-trial-runs/` holds `round1.mah`, `report.mah`, `all.mah`,
`all.zig`, `all.txt`, `claude-r1/score-{1..5}.json` and `operator-v-claude-r1.json`.
CPU 3, same seed and judge as the new operator freeze. Standalone median
[min,max] of five process medians, then 16 alternating AB/BA process pairs.
Times are ns/whole call including caller and clock overhead amortized over
eight calls. Speedup is median [min,max] of paired operator/entrant ratios,
not a quotient of medians. Median sibling activity 42%. No advantage resolved
at n=2. No comparison against another provider qualified.

| Region | Claude standalone | Operator paired | Claude paired | Speedup × |
|---|---:|---:|---:|---:|
| n=2 | 11.38 [11.25,12.62] | 12.56 | 12.50 | 1.00 [0.60,1.67] |
| n=444446 | 23.75 [23.75,25.00] | 15151.50 | 25.12 | 596.53 [385.64,631.18] |
| n=888890 | 23.75 [23.75,25.00] | 24750.69 | 25.00 | 977.20 [610.02,1017.21] |
| n=1333334 | 23.75 [23.75,25.12] | 33476.44 | 25.00 | 1323.30 [832.90,1363.95] |
| n=1777778 | 23.75 [23.75,25.00] | 40396.94 | 25.06 | 1600.46 [1060.44,1674.48] |
| n=2222223 | 23.75 [23.75,25.00] | 48267.88 | 25.69 | 1853.58 [1197.37,1953.61] |
| n=2666667 | 23.88 [23.75,25.12] | 53759.38 | 25.69 | 2083.83 [1382.68,2197.51] |
| n=3111111 | 23.75 [23.75,25.12] | 60204.00 | 25.69 | 2332.61 [1401.71,2453.59] |
| n=3555555 | 23.75 [23.75,25.00] | 66433.19 | 25.62 | 2563.94 [1688.10,2708.57] |
| n=4000000 | 23.75 [23.75,25.00] | 72805.12 | 25.62 | 2791.34 [1847.07,2956.03] |
| n=1000000 | 23.75 [23.75,25.00] | 27220.38 | 25.69 | 1043.70 [687.64,1113.79] |
| mixed | 23.75 [23.75,25.12] | 41705.56 | 25.62 | 1589.31 [1059.54,1700.54] |
| small | 11.38 [11.25,12.50] | 301.12 | 12.50 | 24.19 [15.50,28.96] |
| square | 23.75 [23.75,25.00] | 29410.06 | 25.75 | 1129.45 [749.03,1208.41] |

## Additional authorized sessions, 2026-12-27

`bdef98b9`, same public prompt bytes, judge and limits. One explicit Codex
replacement in `codex-r1-replacement/` (original record unchanged), one
Antigravity and one Grok session. No private feedback or synthesis.

- Antigravity 1.6.4: exit 0, rejected at event 4 (unexpected step), no
  completed lab checks. The recorded category cannot identify the specific
  action or distinguish an unfamiliar event representation from another tool.
- Codex 0.172.0: exit 0, 73 lab calls, final probe ran. The event filter
  rejected event 2 (item, provider error). This is **not** a failing Zig
  test. The launcher cleaned up checked source after validation failed, so
  no independent scoring is possible. Subsequent launches archive practice
  source before parsing but still require validation for admission.
- Grok 1.0.106: timed out at the 30-minute session limit after six
  completed checks. The last check failed. No final submission.

No additional candidate qualified for any of the 14 regions. No further
paid attempts authorized. Keep these integration outcomes distinct from
algorithm quality; no provider comparison follows from missing entries.
## Post-fix blind sessions, 2026-12-27

Bart subsequently authorized three fresh trials. `35b45d6f`, `just --no-deps
trial-post-fix sieve-v2 PROVIDER`, one each, no feedback. All three started
04:33:26 UTC and received byte-identical copies of Claude's original prompt.
Records under `~/Projects/sieve-v2-trial-runs/post-fix/`; older records intact.

- Antigravity 1.6.4 exited 0 after 17s. The validator recognized the direct
  lab tool and reached the result event, but no check was recorded and the
  answer was empty. The stream does not establish why dispatch stopped.
- Grok 1.0.106 reached 30 minutes after two calls. The last build or run
  failed. Prior practice source quarantined. Neither route qualifies in any
  region; no inference about algorithm quality.
- Codex 0.172.0 completed in 28m03s with one warning and 116 checks. Final
  digest `8fe5d08c3a92`. No evidence of outside context in the notes or code.

### Codex source audit

A compile-time sieve in the two coprime residue classes mod 6 emits a prefix
index. Each group of eight 64-integer blocks shares a 16-bit minimum after
subtracting four primes per block. Six bits per block encode the difference
and a sufficient prime cutoff. Deltas ≥12 force the final cutoff so that
subtracting `12 * min(code / 12, 3)` always recovers the delta. This is a
general immutable table, not a timed-case lookup. Below block 64 a direct
mask counts 2 in the slot for 1 (every query includes 2). At the maximum
input the block is 62,500, the last index is 7,804 of 7,805 and no partial
mask is needed.

For partial large blocks AVX2 strikes at most 32 odd positions, using 64,
128, 192 or all 302 odd primes through 2000 (the last batch can stop at 240
below the next factor's square). No prime itself is struck above 4095.
The fixed-point phase error in slot units is at most
`1999 * (62500 * 8 / 2^32 + 1 / 2^16) < 0.27`, below the half-slot bias.
Vector shifts beyond 31 yield zero; BMI2 BZHI and POPCNT count the requested
prefix. No external data, allocation or mutable state.

The inspected object exports only `sieve`, uses x86-64-v3 instructions and
saves only RBP (8 bytes). Text 1,447 bytes, read-only data 65,452 bytes plus
72 bytes of unwind data: **65,524 bytes**, 12 below the cap. The unchanged
source passed the independent segmented probe on **all 3,999,999 inputs**.
Final digest, five score disassemblies and decision pin agree.

### Measurements after the fix

CPU 3, original seed and judge object, eight calls per batch. Each table
shows ns per whole call; ratios are median [min,max] over 16 alternating
pairs. Median sibling activity 0% in each block. Private `post-fix/` holds
`verify.mah`, `round1.mah`, `report.mah`, `head-to-head.mah`, `pin.mah`, raw
samples and object listings. No aggregation across regions or blocks.

| Region | Codex standalone (5) | Operator | Codex | Operator/Codex |
|---|---:|---:|---:|---:|
| n=2 | 11.25 [11.25,11.25] | 11.25 | 11.25 | 1.00 [1.00,1.00] |
| n=444446 | 16.25 [16.25,16.25] | 14144.62 | 16.25 | 870.48 [865.24,930.59] |
| n=888890 | 16.25 [16.25,16.38] | 23045.00 | 16.25 | 1418.27 [1412.80,1522.36] |
| n=1333334 | 17.62 [17.50,18.75] | 30700.62 | 17.50 | 1753.07 [1638.47,1758.86] |
| n=1777778 | 17.62 [17.50,18.75] | 37631.12 | 17.50 | 2150.35 [2123.98,2155.39] |
| n=2222223 | 13.75 [13.75,13.88] | 44060.62 | 13.75 | 3204.41 [3188.06,3210.74] |
| n=2666667 | 13.75 [13.75,13.75] | 50152.06 | 13.75 | 3646.83 [3348.94,3658.95] |
| n=3111111 | 21.25 [21.25,22.50] | 56021.12 | 21.25 | 2636.29 [2616.60,2648.78] |
| n=3555555 | 21.25 [21.25,22.50] | 61601.06 | 21.25 | 2894.75 [2877.14,2927.07] |
| n=4000000 | 11.25 [11.25,11.25] | 67050.62 | 11.25 | 5956.93 [5895.00,6035.53] |
| n=1000000 | 11.38 [11.25,11.38] | 25021.88 | 11.25 | 2223.50 [2187.93,2278.27] |
| mixed | 16.25 [16.25,17.50] | 38190.94 | 16.25 | 2350.21 [2337.45,2394.48] |
| small | 11.25 [11.25,11.25] | 274.25 | 11.25 | 24.38 [24.16,24.71] |
| square | 17.50 [16.38,17.50] | 27189.69 | 16.38 | 1655.35 [1546.26,1705.20] |

Claude first in the opening pair:

| Region | Claude | Codex | Claude/Codex |
|---|---:|---:|---:|
| n=2 | 11.25 | 11.25 | 1.00 [0.69,1.12] |
| n=444446 | 22.50 | 16.25 | 1.38 [1.06,1.39] |
| n=888890 | 22.50 | 16.25 | 1.38 [1.38,1.49] |
| n=1333334 | 22.50 | 17.50 | 1.29 [1.20,1.29] |
| n=1777778 | 22.50 | 17.50 | 1.29 [1.20,1.36] |
| n=2222223 | 22.50 | 13.75 | 1.64 [1.51,1.65] |
| n=2666667 | 22.50 | 13.75 | 1.64 [1.51,1.65] |
| n=3111111 | 22.50 | 21.25 | 1.06 [1.05,1.12] |
| n=3555555 | 22.50 | 21.25 | 1.06 [1.05,1.12] |
| n=4000000 | 22.50 | 11.25 | 2.00 [1.80,2.68] |
| n=1000000 | 22.50 | 11.25 | 2.00 [1.98,2.76] |
| mixed | 22.50 | 16.25 | 1.38 [1.37,1.93] |
| small | 11.25 | 11.25 | 1.00 [0.75,1.00] |
| square | 22.50 | 16.38 | 1.37 [1.29,1.39] |

Codex first in the opening pair:

| Region | Claude | Codex | Claude/Codex |
|---|---:|---:|---:|
| n=2 | 11.25 | 11.25 | 1.00 [0.75,1.11] |
| n=444446 | 22.50 | 16.25 | 1.38 [1.12,1.47] |
| n=888890 | 22.50 | 16.25 | 1.38 [1.20,1.39] |
| n=1333334 | 22.50 | 17.50 | 1.29 [1.05,1.36] |
| n=1777778 | 22.50 | 17.50 | 1.29 [1.00,1.29] |
| n=2222223 | 22.50 | 13.75 | 1.64 [1.64,1.65] |
| n=2666667 | 22.50 | 13.75 | 1.64 [1.64,1.73] |
| n=3111111 | 22.50 | 21.25 | 1.06 [1.05,1.18] |
| n=3555555 | 22.50 | 21.25 | 1.06 [1.05,1.12] |
| n=4000000 | 22.50 | 11.25 | 2.00 [1.90,2.00] |
| n=1000000 | 22.50 | 11.25 | 2.00 [2.00,2.22] |
| mixed | 22.50 | 16.25 | 1.38 [1.29,1.46] |
| small | 11.25 | 11.25 | 1.00 [1.00,1.00] |
| square | 22.50 | 16.38 | 1.37 [1.00,1.38] |

Codex had lower medians in 12 regions in both orders. Neither n=2 nor
small separated. Both 1M and 4M are exact block boundaries (no vector
strikes); their 2× result is not the mixed result (1.38×). These are
measurements of bounded-domain native implementations, not a general
lower bound or a speedup of the Mahina compiler. All three post-fix
reservations are spent. No private feedback, synthesis or further attempts.
