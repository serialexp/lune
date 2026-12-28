# Native text leaves — provisional contract, before measurement

Linux x86-64 SysV, position independent, no allocation, runtime library,
source lookup or overreads. The caller owns inputs and output. Inputs are
immutable NUL-terminated Linux argument strings (0–131071 bytes). The integer
scanner returns (payload, disposition) in RAX:RDX: 1 signed integer, 0 no
number, 2 needs float grammar and conversion. Trim the six ASCII spaces,
accept one sign, decimal in i64 range or arbitrary-length hexadecimal wrapping
modulo 2^64. Decimal overflow must **not** select a default. A second stage
must handle the entire float grammar before this can lower `tonumber`.

Decimal output writes the minimal signed i64 numeral ending at an exclusive
pointer, optionally padded on the left to a minimum width (0–255, spaces,
including the sign in the width). Return the start pointer. Reserve at least
max(width,20) bytes. No terminator. Measure width zero and eight separately.
Check all decimal lengths, signed extrema, zero, both signs, transitions
around powers of ten, longer-than-field outputs and randomized interiors.

Predict a base-100 digit pair table will beat a one-digit reverse loop for
long integers but not one digit. Compare on CPU 3, rotating order; measure
throughput in ns per leaf, excluding syscall and argument setup. No
optimality claims. Blind authorization received after this prediction.

## decimal-v1 before invitations

`just trial-pair decimal-v1` (CPU 3, 16 alternating pairs, 13 samples per
process, 256 distinct output slots), private `~/Projects/decimal-v1-trial-runs/own-pair.json`.
Single vs pair ns/call: full-range width zero 17.00 vs 7.05, width eight
16.73 vs 7.12, short unpadded 3.29 vs 1.88. Even zero unpadded slightly
favored pairs (1.72 vs 1.61), contrary to prediction. Mixed width zero-value
13.29 vs 13.39. Width 255 40.80 vs 32.19. All 52 regions are retained.
The integrated judge uses ns rather than raw TSC and includes pointer stores.
## number-v1 before invitations

Single pass checked integer, then floating grammar only on demand. For
short decimal significands and exact powers of ten one binary64 operation
rounds once. Longer inputs use bounded integer numerator and denominator
and round the normalized quotient with a sticky bit. At most 800 decimal
or 270 hexadecimal significant digits are retained; exact binary64 midpoint
expansions terminate within that precision. O(length) scan, constant scratch.
The complete operation returns kind 2 with binary64 bits, not a retry signal.

Isolated CPU 3, five process medians (`~/Projects/number-v1-trial-runs/own/results.json`):
short 11.91 ns, signed edges 56.66, hex 98.63, fractions 36.63, exponents
725.75, rounding 552.91, invalid 9.41, mixed 78940.06. Endpoint 131071
bytes 142255.50 ns, empty 8.13. All ten lengths retained separately.

## Float contracts before invitations

Distinct ABIs, independent scoring: [shortest](../blind/shortest-v1/TASK.md)
selects the nearest minimum digit sequence in the exact binary midpoint
interval. [Significant](../blind/significant-v1/TASK.md) rounds the exact
digits once at precision P. Both use the operator's bounded base-10^9
expansion, with no calls outside their own image. The trusted judge uses
Zig's shortest renderer and the language decimal oracle, respectively.
CPU 3, five process medians, 13 batches of 64 per region. Shortest: ordinary
321.06 ns, mixed 2964.63, subnormal 14737.77. P=15: ordinary 72.95 ns,
mixed 892.28, subnormal 4920.16. Private results in
`~/Projects/{shortest,significant}-v1-trial-runs/own/results.json`; 16 and
272 separate regions. Both are references to improve, not optimality claims.

## Sealed comparison protocol

Each `regions.csv` contains the median of five process medians in ns/call.
Each `paired.csv` is a **ratio**: median of synthesis / column candidate in
16 alternating process pairs on CPU 3, same seed, reused objects. Lower
than one favors synthesis. Each private `~/Projects/<id>-trial-runs` has
`paired-<name>.json` including disassemblies, raw samples and sibling ticks.
The original operator references are `own`, never synthesis inputs.

- [Parsing](../blind/number-v1/paired.csv): synthesis 0.824 short, 0.118
  mixed vs own; signed edges 1.002 vs Codex R1.
- [UTF-8](../blind/utf8-v1/paired.csv): synthesis 0.929 short ASCII and
  0.323 mixed vs own. Compared to Claude R2, short ASCII 0.847 but mixed
  1.070. The first independent process ranking reversed on ASCII.
- [Integer](../blind/decimal-v1/paired.csv): synthesis 0.480 full and
  0.860 short vs own, but 1.279 for unpadded zero. Against Claude R2,
  short width eight loses at 1.214, unpadded short wins at 0.697.
- [Shortest](../blind/shortest-v1/paired.csv) and
  [significant](../blind/significant-v1/paired.csv) keep every exponent
  region and the latter all 17 precision crossings. No pooled score.

## Transfer

Use the five synthesis sources under `aot/whole/` as operation leaves, not a
shared runtime. They passed 16 additional seeds each before transfer. The
original controls remain in `reference/`; `aot/blind/test_text.mah` tests
both through the isolated judge. Select the syntheses for robust mixed
performance against our controls (not a claim they win every row). Code and
read-only data are linked once at tool build; the script compiler places
only needed images at 64-byte-aligned ELF addresses, including the program
header in its alignment calculation. Target x86-64-v3; no unresolved symbols,
no writable static state. The numeric disposition enters normal virtual
registers, decimal fields use bounded caller-owned space, and only CLI
preflight needs the validation operation.

Potential JIT uses: immutable literal formats permit the same precision
selection, but a dynamic format needs a guard and recovery before any write.
Argument parsing assumes NUL termination, not valid for arbitrary heap
strings with embedded zeros. The table-heavy decimal and float leaves are
not candidates for per-trace copying; code sharing and an amortization
measurement would be needed. No JIT changes.
