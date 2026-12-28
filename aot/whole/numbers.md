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
