# Ring v2: isolating the source gap

Frozen at `8bbdc2d8`, baseline `.zig-cache/gap-a`, image `5452c0fabf7e`.
Use the same checked plan, SysV inputs and mapped caller. Compare each
variant against both the old stencil and independent full hybrid, CPU 3,
16 alternating pairs × 13 samples × 256 calls per region. Reverse control
order on a second private stream. Report paired medians and spread separately.
`perf record` on the full harness mostly samples oracle work; use the judge's
isolated batch intervals, not end-to-end time, for conclusions.

Predictions before sampling:

- **split**: outline the steady path to move saves past short exits. Expect
  faster prefix and zero, possible extra steady jump. Inspect actual saves.
- **mod**: expose the fixed modulus to LLVM for high products and reduction.
  Expect most benefit on the steady path (two corrected remainders).
- **period**: expose period and its reciprocal multiplier. Expect smaller
  steady and prefix gains from immediate phase arithmetic.
- **base**: bias the PIC base to the middle digit table rather than the plan
  start, allowing short displacements. Expect little change. Absolute static
  addressing as in the witness would require a low address; not a legal
  assumption for arbitrary registered pages.
- **constants**, **splitmod**: check whether the two arithmetic facts or
  outlining plus modulus suffice. Expect constants to beat splitmod on mixed.
- **all**: combine the four. Expect improved mixed and prefix medians, not
  necessarily parity. Inspect register allocation and code layout before
  attributing changes. Controls are not compiler policies.

All controls must pass the full row/domain check before timing. Keep the
65,112-byte image envelope and constant work per call. Only transfer a
mechanism with a source-independent proof and reproducible benefit. No LLVM
invocation per source compile. Recheck the full shared matrix on transfer.

### Stream 1 relative to old

| Region | old | split | mod | period | base | constants | splitmod | all |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| t=1 | 1.000 | 0.929 | 0.986 | 1.013 | 1.057 | 1.013 | 0.904 | 0.857 |
| t=456 | 1.005 | 1.014 | 0.937 | 0.990 | 0.995 | 0.924 | 0.942 | 0.941 |
| t=911 | 1.000 | 1.015 | 0.936 | 0.990 | 0.995 | 0.919 | 0.942 | 0.940 |
| t=1366 | 1.000 | 1.010 | 0.931 | 0.990 | 0.995 | 0.909 | 0.936 | 0.931 |
| t=1821 | 1.000 | 1.015 | 0.935 | 0.985 | 0.995 | 0.929 | 0.938 | 0.931 |
| t=2276 | 1.000 | 1.010 | 0.935 | 0.985 | 0.998 | 0.926 | 0.940 | 0.935 |
| t=2731 | 1.000 | 1.015 | 0.937 | 0.986 | 0.995 | 0.927 | 0.941 | 0.940 |
| t=3186 | 1.000 | 1.015 | 0.940 | 0.995 | 0.995 | 0.931 | 0.945 | 0.940 |
| t=3641 | 1.000 | 1.027 | 0.930 | 0.990 | 1.000 | 0.931 | 0.945 | 0.944 |
| t=4096 | 1.000 | 1.010 | 0.935 | 0.985 | 1.000 | 0.927 | 0.931 | 0.935 |
| mixed | 1.000 | 1.009 | 0.933 | 0.986 | 0.995 | 0.925 | 0.933 | 0.929 |
| n<t | 1.000 | 1.000 | 0.974 | 0.913 | 1.026 | 0.878 | 0.888 | 0.791 |
| n near t | 0.993 | 0.999 | 0.967 | 0.959 | 1.008 | 0.928 | 0.928 | 0.857 |
| n=0 | 1.000 | 1.000 | 1.104 | 1.000 | 1.000 | 1.000 | 1.000 | 1.000 |
| n=111111 | 1.002 | 1.014 | 0.949 | 0.986 | 1.007 | 0.946 | 0.939 | 0.936 |
| n=222222 | 1.000 | 1.010 | 0.942 | 0.990 | 1.007 | 0.938 | 0.937 | 0.936 |
| n=333333 | 0.995 | 1.010 | 0.952 | 0.995 | 1.005 | 0.947 | 0.937 | 0.941 |
| n=444444 | 1.005 | 1.010 | 0.944 | 0.995 | 1.000 | 0.937 | 0.932 | 0.932 |
| n=555555 | 1.005 | 1.019 | 0.956 | 0.990 | 1.015 | 0.952 | 0.939 | 0.936 |
| n=666666 | 1.000 | 1.010 | 0.947 | 0.986 | 1.005 | 0.939 | 0.937 | 0.937 |
| n=777777 | 1.000 | 1.014 | 0.951 | 0.988 | 1.010 | 0.943 | 0.936 | 0.936 |
| n=888888 | 0.995 | 1.009 | 0.951 | 0.990 | 1.014 | 0.942 | 0.936 | 0.927 |
| n=1000000 | 1.000 | 1.015 | 0.956 | 0.988 | 1.010 | 0.947 | 0.941 | 0.936 |

### Stream 1 relative to witness

| Region | old | split | mod | period | base | constants | splitmod | all |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| t=1 | 1.145 | 1.063 | 1.147 | 1.143 | 1.201 | 1.154 | 1.013 | 1.063 |
| t=456 | 1.107 | 1.071 | 1.016 | 1.081 | 1.084 | 1.016 | 1.056 | 1.027 |
| t=911 | 1.097 | 1.074 | 1.005 | 1.081 | 1.101 | 1.015 | 1.021 | 1.021 |
| t=1366 | 1.092 | 1.073 | 1.021 | 1.070 | 1.098 | 0.982 | 1.026 | 1.022 |
| t=1821 | 1.103 | 1.068 | 1.028 | 1.088 | 1.112 | 1.002 | 1.060 | 1.027 |
| t=2276 | 1.099 | 1.074 | 1.017 | 1.082 | 1.109 | 1.000 | 1.027 | 1.028 |
| t=2731 | 1.098 | 1.093 | 1.021 | 1.082 | 1.090 | 1.008 | 1.032 | 1.033 |
| t=3186 | 1.087 | 1.057 | 1.029 | 1.086 | 1.095 | 1.009 | 1.026 | 1.032 |
| t=3641 | 1.092 | 1.062 | 1.022 | 1.077 | 1.087 | 1.008 | 1.026 | 1.022 |
| t=4096 | 1.108 | 1.057 | 1.022 | 1.081 | 1.085 | 1.000 | 1.021 | 1.021 |
| mixed | 1.115 | 1.092 | 1.032 | 1.088 | 1.091 | 0.993 | 1.031 | 1.029 |
| n<t | 1.242 | 1.227 | 1.184 | 1.123 | 1.307 | 1.137 | 1.098 | 1.031 |
| n near t | 1.179 | 1.180 | 1.124 | 1.117 | 1.195 | 1.068 | 1.103 | 1.067 |
| n=0 | 1.111 | 1.000 | 1.116 | 1.113 | 1.265 | 1.203 | 1.113 | 0.978 |
| n=111111 | 1.119 | 1.084 | 1.055 | 1.098 | 1.116 | 1.030 | 1.050 | 1.049 |
| n=222222 | 1.113 | 1.073 | 1.049 | 1.097 | 1.105 | 1.036 | 1.061 | 1.043 |
| n=333333 | 1.107 | 1.101 | 1.048 | 1.101 | 1.108 | 1.020 | 1.060 | 1.043 |
| n=444444 | 1.101 | 1.059 | 1.038 | 1.093 | 1.108 | 1.007 | 1.021 | 1.027 |
| n=555555 | 1.107 | 1.078 | 1.048 | 1.086 | 1.114 | 1.026 | 1.026 | 1.033 |
| n=666666 | 1.113 | 1.081 | 1.048 | 1.096 | 1.119 | 1.008 | 1.036 | 1.043 |
| n=777777 | 1.108 | 1.084 | 1.043 | 1.091 | 1.114 | 1.017 | 1.041 | 1.033 |
| n=888888 | 1.101 | 1.090 | 1.045 | 1.085 | 1.103 | 1.012 | 1.027 | 1.027 |
| n=1000000 | 1.102 | 1.079 | 1.048 | 1.086 | 1.119 | 1.030 | 1.032 | 1.027 |

### Stream 2 relative to old

| Region | old | split | mod | period | base | constants | splitmod | all |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| t=1 | 0.999 | 0.927 | 1.029 | 1.016 | 1.039 | 1.029 | 0.911 | 0.927 |
| t=456 | 1.000 | 1.020 | 0.936 | 0.986 | 0.995 | 0.926 | 0.936 | 0.936 |
| t=911 | 1.000 | 1.015 | 0.931 | 0.990 | 1.000 | 0.930 | 0.940 | 0.940 |
| t=1366 | 1.000 | 1.022 | 0.935 | 0.990 | 1.005 | 0.935 | 0.951 | 0.946 |
| t=1821 | 1.000 | 1.015 | 0.935 | 0.985 | 0.995 | 0.928 | 0.940 | 0.945 |
| t=2276 | 1.000 | 1.015 | 0.927 | 0.988 | 0.995 | 0.925 | 0.941 | 0.944 |
| t=2731 | 1.000 | 1.020 | 0.936 | 0.990 | 0.995 | 0.928 | 0.945 | 0.943 |
| t=3186 | 1.000 | 1.015 | 0.931 | 0.990 | 0.995 | 0.930 | 0.938 | 0.935 |
| t=3641 | 1.000 | 1.015 | 0.935 | 0.985 | 0.995 | 0.930 | 0.946 | 0.945 |
| t=4096 | 1.000 | 1.014 | 0.932 | 0.990 | 0.995 | 0.931 | 0.940 | 0.940 |
| mixed | 1.000 | 1.010 | 0.929 | 0.990 | 0.995 | 0.925 | 0.934 | 0.929 |
| n<t | 1.000 | 0.988 | 0.952 | 0.907 | 1.025 | 0.866 | 0.887 | 0.837 |
| n near t | 0.992 | 0.992 | 0.951 | 0.968 | 1.000 | 0.920 | 0.928 | 0.911 |
| n=0 | 1.000 | 1.000 | 1.000 | 1.000 | 1.000 | 1.000 | 0.896 | 1.000 |
| n=111111 | 1.005 | 1.010 | 0.951 | 0.990 | 1.010 | 0.952 | 0.937 | 0.932 |
| n=222222 | 1.000 | 1.010 | 0.946 | 0.990 | 1.005 | 0.935 | 0.931 | 0.931 |
| n=333333 | 1.005 | 1.010 | 0.946 | 0.990 | 1.005 | 0.942 | 0.936 | 0.936 |
| n=444444 | 1.007 | 1.020 | 0.956 | 0.995 | 1.015 | 0.951 | 0.941 | 0.941 |
| n=555555 | 1.000 | 1.015 | 0.946 | 0.995 | 1.005 | 0.941 | 0.941 | 0.937 |
| n=666666 | 1.000 | 1.005 | 0.937 | 0.990 | 1.004 | 0.932 | 0.930 | 0.927 |
| n=777777 | 1.005 | 1.015 | 0.956 | 0.990 | 1.015 | 0.948 | 0.936 | 0.932 |
| n=888888 | 1.000 | 1.012 | 0.951 | 0.990 | 1.010 | 0.941 | 0.941 | 0.936 |
| n=1000000 | 1.005 | 1.020 | 0.952 | 0.990 | 1.010 | 0.946 | 0.941 | 0.941 |

### Stream 2 relative to witness

| Region | old | split | mod | period | base | constants | splitmod | all |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| t=1 | 1.095 | 1.015 | 1.113 | 1.111 | 1.143 | 1.114 | 1.000 | 1.016 |
| t=456 | 1.092 | 1.117 | 1.026 | 1.085 | 1.081 | 1.017 | 1.033 | 1.027 |
| t=911 | 1.098 | 1.113 | 1.027 | 1.087 | 1.092 | 1.022 | 1.033 | 1.022 |
| t=1366 | 1.081 | 1.111 | 1.016 | 1.069 | 1.086 | 1.008 | 1.032 | 1.027 |
| t=1821 | 1.086 | 1.112 | 1.028 | 1.076 | 1.092 | 1.011 | 1.043 | 1.027 |
| t=2276 | 1.093 | 1.115 | 1.028 | 1.083 | 1.093 | 1.019 | 1.038 | 1.028 |
| t=2731 | 1.095 | 1.120 | 1.028 | 1.082 | 1.081 | 1.016 | 1.043 | 1.039 |
| t=3186 | 1.091 | 1.115 | 1.022 | 1.077 | 1.094 | 1.016 | 1.030 | 1.027 |
| t=3641 | 1.081 | 1.097 | 1.021 | 1.071 | 1.073 | 1.000 | 1.021 | 1.011 |
| t=4096 | 1.087 | 1.108 | 1.022 | 1.064 | 1.087 | 1.011 | 1.032 | 1.021 |
| mixed | 1.101 | 1.120 | 1.027 | 1.090 | 1.095 | 1.020 | 1.029 | 1.026 |
| n<t | 1.250 | 1.227 | 1.195 | 1.124 | 1.282 | 1.092 | 1.106 | 1.045 |
| n near t | 1.173 | 1.177 | 1.134 | 1.135 | 1.183 | 1.095 | 1.085 | 1.066 |
| n=0 | 1.116 | 1.111 | 1.232 | 1.116 | 1.116 | 1.116 | 0.999 | 1.111 |
| n=111111 | 1.091 | 1.113 | 1.049 | 1.098 | 1.113 | 1.038 | 1.032 | 1.032 |
| n=222222 | 1.102 | 1.122 | 1.043 | 1.098 | 1.109 | 1.033 | 1.032 | 1.027 |
| n=333333 | 1.100 | 1.113 | 1.043 | 1.081 | 1.096 | 1.032 | 1.033 | 1.027 |
| n=444444 | 1.097 | 1.129 | 1.049 | 1.098 | 1.114 | 1.043 | 1.038 | 1.033 |
| n=555555 | 1.108 | 1.123 | 1.054 | 1.098 | 1.114 | 1.042 | 1.043 | 1.048 |
| n=666666 | 1.103 | 1.107 | 1.043 | 1.098 | 1.102 | 1.033 | 1.033 | 1.027 |
| n=777777 | 1.102 | 1.108 | 1.052 | 1.081 | 1.102 | 1.038 | 1.027 | 1.027 |
| n=888888 | 1.101 | 1.118 | 1.054 | 1.097 | 1.113 | 1.043 | 1.038 | 1.033 |
| n=1000000 | 1.096 | 1.118 | 1.049 | 1.087 | 1.113 | 1.041 | 1.038 | 1.033 |
## Interpretation

`just aot-ring-gap ../ring-v2-trial-runs/gap-1 3`. Private `summary.txt`
has ns/call and ratio ranges, `metadata.txt` the hashes and SMT ticks.
The old control matched the original 1112 code bytes. Stream 1 vs witness
had 40/52 busy ticks for base and 29/45 for constants: don't claim parity
from that mixed reversal. Both old-reference blocks show a 7% mixed gain
from modulus alone, 1–1.4% from period and 7.5% together. The biased base
lost on prefix and gained only 0.5% mixed. Outlining alone saved three of
six initial pushes, not all six, and cost 1% mixed. With modulus it moved
all pushes past the zero and prefix exits. All four together cut prefix
16–21%, mixed 7%, t=1 7–14%. Constants alone trade worse t=1 for slightly
better steady throughput. No blanket split or address-bias policy follows.

Transfer prediction: a typed equal-width immediate binding for a certified
multiply-high reciprocal, modulus and phase operands plus a separated steady
path will improve mixed and prefix on both streams. Keep the generic path
for unprovable divisors. Compare the actual mapped output, not just LLVM's
fixed-constant controls. No new providers or changes to the live JIT.

### First transfer and additional control

`gap-2` had 56–96% sibling occupancy. With the other CPU job gone,
`gap-3` repeated the same code (1/40 and 4/41 sibling ticks vs old).
Mixed ratios 0.953/0.969 and prefix 0.841/0.847. Disassembly shows each
inline-asm modulus definition survived separately even inside the unrolled
power walk. Predict that explicitly sharing the invariant operand within
one path will improve mixed without giving back the prefix benefit. Check
all regions again before freezing.
## Source transfer

`gap-4` shared the modulus, but also moved the old control's load (first
difference byte 731), so discard its old comparisons. `gap-5` restored
and now checks the exact old code SHA; bound template plus directory
`0c92fae59920` unchanged from gap-4. `just aot-ring-gap <fresh> 3 transfer`.
Below, paired medians B/A [min,max] with B the mapped compiler output,
A the old stencil or native witness. Both blocks saw SMT activity (15–32
busy ticks in 41–49); compare paired samples, not separately divided
medians. No universal win claimed from overlapping intervals. The primary
mixed and prefix predictions held in both blocks. The mixed residual vs
witness is 2.5–3.0%; the zero path still reads the initial value.

| Region | old 1 | old 2 | witness 1 | witness 2 |
| --- | ---: | ---: | ---: | ---: |
| t=1 | 0.9566 [0.9552,0.9580] | 0.8759 [0.5403,1.4508] | 1.0342 [0.6943,1.0644] | 1.0315 [0.8485,1.0624] |
| t=456 | 0.9345 [0.7910,1.2126] | 0.9823 [0.8112,1.1174] | 1.0308 [0.7275,1.0616] | 1.0464 [0.8965,1.1100] |
| t=911 | 0.9413 [0.8973,1.4684] | 0.9385 [0.8145,0.9551] | 1.0347 [0.9189,1.3349] | 1.0264 [1.0261,1.0319] |
| t=1366 | 0.9855 [0.9284,1.1038] | 0.9405 [0.7818,0.9921] | 1.0229 [0.8920,1.1478] | 1.0264 [0.9857,1.4322] |
| t=1821 | 0.9563 [0.9516,0.9653] | 0.9622 [0.7927,1.1579] | 1.0422 [1.0340,1.0478] | 1.0324 [0.8028,1.1628] |
| t=2276 | 0.9469 [0.9424,0.9518] | 0.9465 [0.6352,0.9511] | 1.0215 [0.9669,1.0589] | 1.0372 [0.8708,1.1115] |
| t=2731 | 0.9413 [0.9372,0.9457] | 0.9491 [0.8128,1.2137] | 1.0319 [1.0211,1.5240] | 1.0430 [0.8481,1.2629] |
| t=3186 | 0.9508 [0.6794,1.4241] | 0.9465 [0.8974,1.4419] | 1.0380 [0.8706,1.2658] | 1.0370 [0.8968,1.3596] |
| t=3641 | 0.9503 [0.8108,1.1431] | 0.9585 [0.8880,1.0626] | 1.0399 [1.0372,1.0931] | 1.0318 [0.6609,1.0372] |
| t=4096 | 0.9479 [0.7769,1.1113] | 0.9391 [0.7733,0.9896] | 1.0402 [0.9655,1.1456] | 1.0268 [0.9766,1.5579] |
| mixed | 0.9417 [0.7398,0.9688] | 0.9438 [0.9211,0.9656] | 1.0304 [1.0247,1.3141] | 1.0249 [1.0204,1.5279] |
| n<t | 0.8341 [0.7544,1.1425] | 0.8795 [0.6997,1.2026] | 1.0613 [1.0469,1.0768] | 1.0587 [0.8462,1.0729] |
| n near t | 0.9225 [0.7717,1.1108] | 0.9121 [0.7677,1.0784] | 1.0890 [0.7086,1.6362] | 1.0720 [0.8845,1.2218] |
| n=0 | 0.8399 [0.7369,0.9419] | 0.8805 [0.7199,1.1833] | 1.1134 [1.0907,1.1159] | 1.1305 [1.0172,1.1883] |
| n=111111 | 0.9471 [0.6093,1.0676] | 0.9331 [0.7726,1.4546] | 1.0413 [0.9261,1.2946] | 1.0291 [0.8742,1.0324] |
| n=222222 | 0.9740 [0.8144,1.1113] | 0.9381 [0.7607,1.0598] | 1.0321 [0.8599,1.3106] | 1.0074 [0.8677,1.2106] |
| n=333333 | 0.9379 [0.9379,0.9467] | 0.9566 [0.9518,0.9612] | 1.0255 [0.6577,1.0265] | 1.0313 [0.7739,1.2608] |
| n=444444 | 0.9436 [0.9083,1.0585] | 0.9475 [0.7976,1.2351] | 1.0261 [1.0203,1.4317] | 1.0321 [0.9806,1.0925] |
| n=555555 | 0.9378 [0.9331,0.9424] | 0.9430 [0.7124,0.9477] | 1.0316 [1.0268,1.5323] | 1.0254 [0.6984,1.4459] |
| n=666666 | 0.9373 [0.7678,1.1014] | 0.9563 [0.9475,1.1825] | 1.0335 [0.9335,1.1307] | 1.0317 [1.0263,1.0364] |
| n=777777 | 0.9479 [0.6310,1.0355] | 0.9477 [0.9246,1.2476] | 1.0263 [1.0214,1.0315] | 1.0320 [0.8675,1.2901] |
| n=888888 | 0.9419 [0.7103,0.9807] | 0.9477 [0.9430,1.1521] | 1.0420 [0.7910,1.0475] | 1.0038 [0.8854,1.1128] |
| n=1000000 | 0.9481 [0.8197,1.1087] | 0.9417 [0.7843,1.0854] | 1.0525 [1.0465,1.5000] | 1.0959 [1.0269,1.2827] |
