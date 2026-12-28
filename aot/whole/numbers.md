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
