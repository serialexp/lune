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
