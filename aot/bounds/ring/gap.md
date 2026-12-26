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
