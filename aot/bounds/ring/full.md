# Ring v2 — full-range native hybrid

[Contract](../../blind/ring-v2/TASK.md) · [comparators A and B](../../blind/ring-v2/revisions.md)

## Frozen before paired timing

A valuation of the two input registers is unavoidable: varying either at
fixed other can change the result. No table effect escapes and no particular
multiply or memory access is required by the semantics. Restrict the search
to a full rectangular table, one u32 homogeneous coefficient and a uniform
number of u32 phase anchors per length, plus separate nonempty power tables.
Three anchors need 4096 × 16 bytes before powers, so at most two fit.

Use the independently derived recurrence in `coeff.zig`. Write H=h/30,
F[b]=(g[b*d]−g[(b−1)*d])/30, d=t mod 13, with all phases cyclic and
arithmetic modulo M. H[b]=31^t H[b−1]+F[b]. A forward walk of k steps
expands 31^j H[b] into k+1 powers; a backward walk of k>0 needs k because
the first subtraction shares the anchor power. No factoring, extra anchors
or elision of particular zero coefficients in this grammar. A single anchor
covers at most 2L phases in L terms; two cannot cover 13 with L=3. Rotate
one anchor to zero and enumerate every other position and both directions:
separations 5 through 8 attain **four terms**. Use 6 as the representative.
Four power terms require at least four coefficient products in this grammar,
so at W such products/cycle the optimistic floor is 4/W cycles per call on
the general steady path, excluding power construction and all other work.
Not a calibrated hardware floor or a global minimum.

The hybrid spends space freed by splitting the long power into three digits
on direct fractional rows for lengths 1–8. It evaluates equality with the
prefix, returns the empty fold immediately, and reconstructs four powers in
parallel otherwise. Controls remove the small rows (`uniform`) or send
equality to steady state (`strict`). Expect lower small-length cost vs B,
lower transition cost vs strict, and a possible long-path penalty from the
extra digit vs B. No pooled winner. Compare directly against A and B and
both controls, CPU 3, same private inputs and 16 alternating pairs each.
## Second prediction

The first hybrid lost on short prefixes (1.297× B). Factor the inverse of
30 into the five high power digits of the prefix, compute the initial sum
by complete periods, and dispatch the prefix before the tiny-length test.
Expect faster prefixes than the first hybrid without affecting steady work.
### First hybrid: paired ratios (wins out of 16)

Sibling busy medians / maxima (fraction of ticks), then hybrid divided by
comparator for each region. The high sibling activity affects close calls.

```text
full-1/revision-claude-r1.json	0.2894736842105263	0.9777777777777777
full-1/revision-synthesis.json	0.2597840755735492	0.7948717948717948
full-1/strict.json	0.22652916073968704	0.6585365853658537
full-1/uniform.json	0.02702702702702703	0.3684210526315789
| t=1 | 0.61564 (16) | 0.32066 (16) | 1.00000 (6) | 0.34123 (16) |
| t=456 | 0.95897 (12) | 0.99503 (13) | 1.00499 (7) | 1.07060 (0) |
| t=911 | 0.94709 (15) | 1.00000 (7) | 1.00000 (7) | 1.07108 (0) |
| t=1366 | 0.96600 (10) | 1.01031 (2) | 0.99503 (10) | 1.07186 (0) |
| t=1821 | 0.94696 (13) | 0.99498 (10) | 1.00252 (5) | 1.07711 (0) |
| t=2276 | 0.95143 (13) | 0.98998 (9) | 1.00230 (5) | 1.06599 (0) |
| t=2731 | 0.94659 (12) | 0.98967 (10) | 0.99975 (8) | 1.06901 (1) |
| t=3186 | 0.94639 (13) | 0.97994 (12) | 1.00000 (8) | 1.04923 (0) |
| t=3641 | 0.94777 (14) | 0.98992 (11) | 0.99269 (9) | 1.06570 (0) |
| t=4096 | 0.94643 (13) | 0.98994 (11) | 0.99721 (8) | 1.05556 (0) |
| mixed | 0.94052 (12) | 1.00974 (4) | 0.98557 (11) | 1.04924 (2) |
| n<t | 1.09265 (5) | 1.29704 (3) | 0.98904 (9) | 1.05938 (2) |
| n near t | 0.98360 (10) | 0.81789 (13) | 0.77411 (15) | 1.06015 (1) |
| n=0 | 0.41113 (16) | 0.48645 (16) | 0.99707 (9) | 0.97067 (9) |
| n=111111 | 0.97344 (11) | 1.00463 (6) | 0.97827 (13) | 1.03657 (0) |
| n=222222 | 0.95647 (11) | 0.97548 (13) | 0.98531 (11) | 1.02101 (2) |
| n=333333 | 0.97618 (13) | 1.01038 (6) | 0.99517 (10) | 1.04720 (0) |
| n=444444 | 0.96609 (15) | 1.00245 (6) | 0.98062 (14) | 1.03606 (0) |
| n=555555 | 0.96897 (12) | 1.00988 (4) | 0.97601 (12) | 1.03692 (1) |
| n=666666 | 0.98594 (11) | 1.02705 (3) | 0.98571 (14) | 1.05948 (1) |
| n=777777 | 0.94686 (11) | 0.96593 (11) | 0.98053 (13) | 1.03111 (2) |
| n=888888 | 0.95932 (12) | 1.09320 (8) | 0.98536 (10) | 1.03135 (0) |
| n=1000000 | 1.00000 (6) | 1.00488 (6) | 1.00243 (7) | 1.03131 (1) |
```
## Final hybrid: paired measurements

`just trial-ring-full <fresh-directory>` generates all 4096 rows in trusted
Zig, emits constants (not cached answers) and validates three standalone
entries under the frozen sandbox. Private `~/Projects/ring-v2-trial-runs/`
contains `full-1`, `full-2`, `hybrid.mah`, `hold.mah` and `hybrid-report.mah`.
Final hybrid `f2d74c21969b`: 63,112 bytes read-only, 80 bytes unwind data,
1,033 bytes text. No heap or mutable state. The signed walk offsets are in
[−4,3], so adding 16384 before indexing covers every padded term. At most
five products of reduced values contribute before reduction (the first
weight combines two); the remaining quadratic is below 4096²·M plus
lower-order terms. The tiny path's fractional dot uses total weight below
2M+10. All fit the [fractional reduction proof](../../blind/ring/synthesis.md).
Tests check every prefix directly, every length and phase against uncompressed
coefficients at representative offsets, and every long power by recurrence.

Ratios are hybrid/comparator (wins out of 16). Absolute ns/call [range] are
from the B comparison only, not the best block. SMT contention makes its
absolute spread large. `first` compares the **combined** prefix and dispatch
change, not an isolated instruction cost.

```text
revision-claude-r1: sibling median 41.6% max 100.0%
revision-synthesis: sibling median 42.3% max 100.0%
strict: sibling median 53.2% max 97.6%
uniform: sibling median 5.5% max 80.5%
first: sibling median 2.7% max 97.6%
```

| Region | / A | ns/call | / B | / strict | / uniform | / first |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| t=1 | 0.599 (16) | 2.50 [2.39,4.11] | 0.309 (16) | 0.966 (13) | 0.337 (16) | 0.970 (12) |
| t=456 | 0.895 (13) | 7.61 [7.28,11.27] | 0.942 (13) | 0.990 (10) | 1.028 (3) | 0.949 (13) |
| t=911 | 0.901 (11) | 8.53 [7.20,12.60] | 0.942 (15) | 0.992 (9) | 1.028 (3) | 0.947 (13) |
| t=1366 | 0.905 (11) | 7.57 [7.24,11.66] | 0.949 (15) | 0.994 (8) | 1.034 (4) | 0.943 (14) |
| t=1821 | 0.903 (13) | 7.63 [7.28,11.58] | 0.949 (13) | 1.000 (8) | 1.039 (1) | 0.956 (13) |
| t=2276 | 0.905 (13) | 9.00 [7.16,12.13] | 0.949 (15) | 1.010 (6) | 1.036 (2) | 0.950 (15) |
| t=2731 | 0.899 (12) | 7.52 [7.16,11.50] | 0.939 (13) | 1.006 (7) | 1.037 (1) | 0.952 (13) |
| t=3186 | 0.880 (13) | 8.83 [7.05,11.90] | 0.930 (14) | 1.009 (5) | 1.017 (2) | 0.952 (13) |
| t=3641 | 0.887 (11) | 7.39 [7.05,12.17] | 0.928 (15) | 0.994 (9) | 1.013 (2) | 0.942 (14) |
| t=4096 | 0.892 (12) | 7.42 [7.04,11.55] | 0.927 (15) | 0.998 (8) | 1.016 (4) | 0.962 (11) |
| mixed | 0.912 (11) | 7.75 [7.44,11.89] | 0.949 (13) | 1.038 (3) | 1.015 (4) | 0.947 (13) |
| n<t | 0.811 (12) | 2.62 [2.50,4.11] | 0.916 (13) | 1.033 (2) | 1.017 (2) | 0.729 (14) |
| n near t | 0.840 (13) | 4.27 [4.07,6.93] | 0.689 (15) | 0.733 (12) | 1.010 (3) | 0.849 (13) |
| n=0 | 0.457 (16) | 1.37 [1.14,2.27] | 0.486 (16) | 0.991 (8) | 0.999 (8) | 0.991 (8) |
| n=111111 | 0.900 (11) | 7.51 [7.28,11.94] | 0.924 (13) | 1.000 (8) | 0.979 (14) | 0.933 (13) |
| n=222222 | 0.892 (13) | 7.51 [7.08,11.39] | 0.892 (14) | 0.996 (9) | 0.973 (15) | 0.943 (14) |
| n=333333 | 0.901 (12) | 7.59 [7.24,11.50] | 0.921 (14) | 1.014 (6) | 0.984 (13) | 0.930 (13) |
| n=444444 | 0.894 (13) | 7.50 [7.16,11.86] | 0.915 (14) | 0.987 (9) | 0.984 (14) | 0.924 (15) |
| n=555555 | 0.909 (10) | 7.47 [7.20,11.27] | 0.907 (15) | 0.965 (11) | 0.978 (13) | 0.918 (14) |
| n=666666 | 0.897 (14) | 7.63 [7.20,11.62] | 0.912 (15) | 0.995 (9) | 0.989 (13) | 0.913 (14) |
| n=777777 | 0.890 (13) | 7.55 [7.20,11.55] | 0.914 (14) | 1.003 (6) | 0.971 (13) | 0.940 (13) |
| n=888888 | 0.910 (10) | 7.55 [7.20,11.27] | 0.913 (14) | 0.989 (11) | 0.974 (13) | 0.936 (12) |
| n=1000000 | 0.932 (9) | 10.47 [7.16,11.90] | 0.918 (11) | 1.018 (6) | 0.973 (14) | 0.922 (13) |

### Second seed, frozen final hybrid (same units)

```text
hold-revision-claude-r1: sibling median 13.2% max 87.8%
hold-revision-synthesis: sibling median 71.6% max 100.0%
hold-baseline-operator: sibling median 77.6% max 100.0%
```

| Region | / A | ns/call | / B | / operator |
| --- | ---: | ---: | ---: | ---: |
| t=1 | 0.589 (16) | 2.84 [2.43,3.99] | 0.305 (16) | 0.235 (16) |
| t=456 | 0.910 (14) | 9.04 [7.44,12.13] | 0.916 (14) | 0.655 (16) |
| t=911 | 0.897 (15) | 10.49 [7.36,12.09] | 0.919 (16) | 0.658 (14) |
| t=1366 | 0.890 (15) | 10.53 [7.32,12.76] | 0.947 (12) | 0.618 (16) |
| t=1821 | 0.906 (14) | 10.45 [7.28,12.80] | 0.940 (12) | 0.596 (16) |
| t=2276 | 0.894 (14) | 10.10 [7.12,12.05] | 0.926 (14) | 0.635 (15) |
| t=2731 | 0.904 (13) | 7.52 [7.28,11.62] | 0.930 (15) | 0.681 (16) |
| t=3186 | 0.906 (14) | 9.55 [7.24,11.20] | 0.864 (15) | 0.668 (16) |
| t=3641 | 0.900 (16) | 7.50 [7.20,11.11] | 0.928 (14) | 0.677 (15) |
| t=4096 | 0.902 (14) | 7.75 [7.20,11.31] | 0.913 (13) | 0.653 (15) |
| mixed | 0.906 (14) | 9.33 [7.48,12.13] | 0.932 (14) | 0.679 (15) |
| n<t | 0.800 (14) | 3.23 [2.54,3.99] | 0.896 (13) | 0.528 (16) |
| n near t | 0.838 (14) | 5.05 [4.11,6.54] | 0.678 (16) | 0.586 (16) |
| n=0 | 0.410 (16) | 1.68 [1.33,2.66] | 0.490 (16) | 1.097 (5) |
| n=111111 | 0.899 (14) | 10.39 [7.24,11.47] | 0.910 (13) | 0.697 (16) |
| n=222222 | 0.892 (14) | 9.02 [7.20,11.62] | 0.894 (15) | 0.594 (16) |
| n=333333 | 0.897 (14) | 10.31 [7.28,11.59] | 0.916 (11) | 0.662 (16) |
| n=444444 | 0.902 (13) | 10.72 [7.24,11.62] | 0.885 (15) | 0.637 (16) |
| n=555555 | 0.893 (14) | 7.73 [7.24,11.43] | 0.894 (15) | 0.627 (16) |
| n=666666 | 0.898 (14) | 8.90 [7.28,11.27] | 0.908 (14) | 0.636 (16) |
| n=777777 | 0.903 (13) | 10.02 [7.24,12.05] | 0.909 (13) | 0.639 (16) |
| n=888888 | 0.888 (14) | 10.31 [7.20,12.37] | 0.894 (15) | 0.667 (16) |
| n=1000000 | 0.900 (12) | 7.79 [7.24,12.09] | 0.912 (13) | 0.629 (15) |
## Decision

Carry the final hybrid forward as a native target, not as a proven optimum.
It had lower paired medians than both revisions in each of 23 regions on
both seeds. The small path and moving equality to the prefix help their
intended regimes (0.337× uniform at t=1; 0.733× strict near n=t). Neither
is free: uniform leads by up to 3.9% on the large fixed lengths and strict
wins the mixed control. The operator leads at zero on the second seed, and
only 9/16 pairs favored the hybrid against A at max n on the first. Treat
small margins cautiously given the sibling load. The bound says nothing
about other table layouts, direct fractional row counts, or the best possible
throughput. The first implementation is archived as source in `full-1`;
only the final implementation is generated by the current recipe.
