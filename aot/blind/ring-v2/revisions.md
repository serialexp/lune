# Ring v2 — revisions, 2026-12-26

[Protocol and unchanged baselines](README.md). Six fresh requests, one per
lane; no retries or further synthesis. Only the corresponding previous version
and its new measurements, or a fixed failure category, accompanied the packet.
This is revision evidence, not a new blind cohort.

* Claude R1 revision `86ac12566701`: three phase anchors per length, at most
  two steps to the desired phase; separate table through length 32. Prefix
  includes equality. 64,468 bytes `.rodata`, 749 bytes `.text`.
* Synthesis revision `0fec43f60351`: two anchors (0 and 7), four masked
  power terms with biased exponents. Equality goes to the steady path.
  64,592 bytes `.rodata`, 733 bytes `.text`.
* Claude R2 revision and Antigravity: Zig compiler `OutOfMemory` under the
  unchanged 512 MiB cap. Retain the original Claude R2. Codex: invalid or
  failed response. No source accepted from that route.

Both reviewed listings are leaves with one unsigned division on the steady
path, no runtime loops, no writable data and only saved registers and bounded
scratch. The largest negative power offsets are −2t and −3t respectively;
8192 and 12288 biases cover t=4096. Biased n never exceeds 1,012,288. In
the synthesis the high power digit uses an upward fraction times one reduced
low digit, well within the one-sided error bound. The four weighted products
sum to less than 5M² (first coefficient may combine two residues), below
2^64. These checks and two seeded passes are not an exhaustive equivalence
proof. A compiler transfer still needs an independent derivation.

## Matched comparisons

A = revised Claude R1; B = revised synthesis. First two columns: ns/call,
median of five processes. Last three: median paired new/old, number of new
wins in parentheses, 16 alternating pairs each. Sibling busy median 0%,
maximum 8.3%, 7.2%, 2.9% respectively. No pooled rank. B generally leads on
mixed and large lengths. A leads at t=1 and around n=t. Treat the 0.3%
difference at n=1,000,000 as unresolved. Neither revision beats its own
predecessor at t=1; the operator remains faster at n=0.

| Region | A | B | A / old A | B / old B | B / A |
| --- | ---: | ---: | ---: | ---: | ---: |
| t=1 | 3.99 | 7.63 | 1.26887 (0) | 3.47373 (0) | 1.92653 (0) |
| t=456 | 7.91 | 7.59 | 0.00555 (16) | 0.00522 (16) | 0.96114 (15) |
| t=911 | 7.91 | 7.55 | 0.00300 (16) | 0.00282 (16) | 0.96516 (16) |
| t=1366 | 7.87 | 7.51 | 0.00205 (16) | 0.00192 (16) | 0.95997 (15) |
| t=1821 | 7.87 | 7.52 | 0.00155 (16) | 0.00147 (16) | 0.96430 (14) |
| t=2276 | 7.83 | 7.55 | 0.00125 (16) | 0.00118 (16) | 0.96784 (15) |
| t=2731 | 7.83 | 7.52 | 0.00105 (16) | 0.00099 (16) | 0.96976 (15) |
| t=3186 | 7.79 | 7.48 | 0.00090 (16) | 0.00085 (16) | 0.96429 (15) |
| t=3641 | 7.83 | 7.52 | 0.00079 (16) | 0.00075 (16) | 0.95988 (14) |
| t=4096 | 7.87 | 7.48 | 0.00070 (16) | 0.00066 (16) | 0.96263 (15) |
| mixed | 8.06 | 7.75 | 0.00138 (16) | 0.00129 (16) | 0.96156 (15) |
| n<t | 3.09 | 2.66 | 0.00102 (16) | 0.00089 (16) | 0.87084 (16) |
| n near t | 4.78 | 5.83 | 0.00082 (16) | 0.00099 (16) | 1.21806 (1) |
| n=0 | 3.09 | 2.66 | 0.00279 (16) | 0.00248 (16) | 0.87204 (16) |
| n=111111 | 7.95 | 7.75 | 0.00144 (16) | 0.00136 (16) | 0.97542 (14) |
| n=222222 | 7.87 | 7.75 | 0.00131 (16) | 0.00126 (16) | 0.98019 (14) |
| n=333333 | 7.95 | 7.82 | 0.00129 (16) | 0.00124 (16) | 0.97319 (15) |
| n=444444 | 7.95 | 7.71 | 0.00128 (16) | 0.00122 (16) | 0.97307 (14) |
| n=555555 | 7.98 | 7.75 | 0.00116 (16) | 0.00111 (16) | 0.96797 (15) |
| n=666666 | 7.98 | 7.79 | 0.00154 (16) | 0.00147 (16) | 0.97517 (14) |
| n=777777 | 7.91 | 7.75 | 0.00148 (16) | 0.00142 (16) | 0.98478 (14) |
| n=888888 | 7.91 | 7.75 | 0.00124 (16) | 0.00119 (16) | 0.97566 (14) |
| n=1000000 | 7.75 | 7.75 | 0.00137 (16) | 0.00135 (16) | 1.00281 (5) |
## Separate non-blind comparator

Grok R2 revision `824d7b3d7389` referred to instructions absent from its
packet. It uses repeated squaring and fixed 13-phase sums rather than a
per-length table. The largest residue-indexed access is 14 in 15 elements;
weighted ordinary sums are below 12·4096·4099/2, reduced products below M².
296 bytes of read-only data, 0x338-byte main frame plus local helpers.
Measured after the rotating A/B block because it arrived later. Paired only
against its own predecessor; sibling busy median 0%, maximum 7.5%.

| Region | ns/call | New / old (wins) |
| --- | ---: | ---: |
| t=1 | 79.95 | 0.21417 (16) |
| t=456 | 487.59 | 0.35066 (16) |
| t=911 | 497.26 | 0.20787 (16) |
| t=1366 | 496.40 | 0.14672 (16) |
| t=1821 | 496.16 | 0.11367 (16) |
| t=2276 | 502.66 | 0.09371 (16) |
| t=2731 | 505.36 | 0.07944 (16) |
| t=3186 | 505.52 | 0.06875 (16) |
| t=3641 | 506.69 | 0.06081 (16) |
| t=4096 | 505.83 | 0.05424 (16) |
| mixed | 544.46 | 0.10554 (16) |
| n<t | 110.71 | 0.03492 (16) |
| n near t | 115.88 | 0.02294 (16) |
| n=0 | 1.25 | 1.00000 (6) |
| n=111111 | 502.43 | 0.10298 (16) |
| n=222222 | 510.57 | 0.09762 (16) |
| n=333333 | 509.31 | 0.09529 (16) |
| n=444444 | 508.34 | 0.09377 (16) |
| n=555555 | 513.50 | 0.08645 (16) |
| n=666666 | 511.35 | 0.11247 (16) |
| n=777777 | 509.74 | 0.10799 (16) |
| n=888888 | 511.04 | 0.09249 (16) |
| n=1000000 | 501.29 | 0.10105 (16) |

## Second-seed check

One additional isolated process per version, ns/call. The public grid is
unchanged; the private pairs and order change. No feedback or tuning on
these results. See `validate.mah` and `validation-1.json` in the private
archive. Not a paired speed comparison.

| Region | Operator | A | B | Grok |
| --- | ---: | ---: | ---: | ---: |
| t=1 | 10.21 | 3.95 | 7.59 | 81.13 |
| t=456 | 11.55 | 7.87 | 7.59 | 488.92 |
| t=911 | 11.15 | 7.83 | 7.55 | 496.95 |
| t=1366 | 11.74 | 7.82 | 7.44 | 497.92 |
| t=1821 | 11.82 | 7.79 | 7.44 | 497.54 |
| t=2276 | 11.08 | 7.75 | 7.32 | 502.11 |
| t=2731 | 11.00 | 7.95 | 7.48 | 507.00 |
| t=3186 | 10.88 | 7.91 | 7.48 | 506.41 |
| t=3641 | 10.37 | 7.79 | 7.51 | 508.25 |
| t=4096 | 11.19 | 7.79 | 7.48 | 506.85 |
| mixed | 11.27 | 8.02 | 7.67 | 543.63 |
| n<t | 5.09 | 3.09 | 2.66 | 111.54 |
| n near t | 7.04 | 4.77 | 5.79 | 116.51 |
| n=0 | 1.10 | 3.09 | 2.66 | 1.33 |
| n=111111 | 10.29 | 7.83 | 7.67 | 505.75 |
| n=222222 | 12.09 | 7.87 | 7.63 | 507.32 |
| n=333333 | 10.80 | 7.95 | 7.67 | 508.53 |
| n=444444 | 11.19 | 7.87 | 7.63 | 513.85 |
| n=555555 | 11.51 | 7.87 | 7.71 | 512.37 |
| n=666666 | 11.23 | 7.91 | 7.67 | 511.19 |
| n=777777 | 12.02 | 7.91 | 7.67 | 513.46 |
| n=888888 | 11.15 | 7.91 | 7.67 | 514.09 |
| n=1000000 | 11.70 | 7.87 | 7.67 | 510.76 |
