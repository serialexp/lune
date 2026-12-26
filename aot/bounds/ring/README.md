# Loop ring — native bounds

[Contract](../../blind/ring/TASK.md) · [operator algebra](../../blind/ring/reference/README.md) · [synthesis](../../blind/ring/synthesis.md)

## Before witness timing

Unconditionally the returned value must depend on both inputs: at t=1,
changing n from 0 to 1 changes 0 to 2, and at n=1, changing t from 1 to 13
changes 2 to 728. The ABI supplies them in separate registers. There are no
required guest-memory effects, no observable intermediate reductions and no
linear lower bound from the source loops. Even the number of multiplies is
not an unrestricted bound. Independent calls can overlap; a dependency path
for one result is not a throughput floor.

Fix the five-term formula, a table for every length 1–88, four 16-slot
columns of 64-bit coefficients, quotient and multiplier in spare slots, and
4096 bytes reserved for shared constants/padding. Split the exponent into
k low bits and a high digit. Enumerate k=0..20 (all bits of the domain),
ordinary or one-sided fractional residues, separate or pair-interleaved
columns. Require a direct low-digit lookup for the remainder 0..87 and a
64 KiB budget. The exact charge is `88*512 + 4096 + 4*2^k +
8*(1+floor(1000000/2^k))`. Only k=10 and 11 survive, eight plans total.

The objective is scalar integer products on the straight path, not total
instructions. This grammar prescribes a reciprocal product for q, a product
for q*t, two sparse phase products, the split power product and three weighted
products. Two conversions each require one high product for fractional scaling
or high and low products for ordinary remainder. Hence 10 versus 12 and
four minimizers. This counts a chosen lowering, not arbitrary x86. For a
machine sustaining W such products per cycle the optimistic resource floor
is 10/W cycles per call, ignoring all other constraints. No calibrated W or
cycle prediction is assumed. Check actual listings independently.

Prediction: fractional plans have less product pressure. Compare the two
reductions at fixed layout and radix; abstain between radix splits and layouts.
Run `just trial-ring-bounds <fresh-directory>` to build the finite search,
test its arithmetic and materialize every plan. Validation uses public seed
1234, not the timing block. Each standalone entry concatenates our own
coefficient derivation, three plan constants and the evaluator; no entrant
source is linked or copied. Pair every minimum against synthesis using the
frozen private cohort. Keep the same CPU and 16 alternating pairs per block.
## Results — 2026-12-26

`~/Projects/ring-v1-trial-runs/bounds/` contains all eight validated listings;
`operator/bounds.mah` produced `bound-*.json` (same CPU 3 and judge). Only
comments in coeff.zig changed after measurement. All eight match the product
counts. The five-term identity matched an incremental array for every one of
87,996,172 pairs with `1<=t<=88, t<=n<=1000000`. For `t>88` compute the same
coefficients locally; the block denominator is nonzero for all 4096 lengths
as checked separately by the search test, including aligned lengths. For `n<t` only first writes occur. No guest allocation.

| k, columns | fractional / ordinary t=64,16 | fractional / synthesis t=64,16 | wins vs synthesis |
| --- | --- | --- | --- |
| 10 separate | .851, .853 | .983, .990 | 11, 11 |
| 10 paired | .879, .856 | 1.019, 1.048 | 0, 1 |
| 11 separate | .864, .845 | 1.000, 1.009 | 7, 5 |
| 11 paired | .883, .872 | 1.035, 1.038 | 1, 0 |

Fractional scaling improved all eight matched medians (117 of 128 pairs),
not just the synthesis comparison. Interleaving adds two address instructions
on this build. Sibling busy medians 5.3–32.5%, max 90%; the 11-separate block
in particular does not resolve a difference. Freeze **10fs** as the independent
witness: 2.230 and 2.045 ns/call against 2.270 and 2.074 for synthesis. Ratios
range .966–1.482 and .963–1.581, so call this a tie, not a new speed record.
No remaining product gap within the grammar; no unrestricted optimum claimed.
