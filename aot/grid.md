# From packed grid instructions back to a callable

[Native experiment](bounds/pi/README.md) → [arithmetic effects](grid.zig) →
[direct emission](grid_native.zig) → [source derivation](source_grid.zig).

```
just aot-grid bench/pi_leibniz.lua leibniz 50000000 5000000 .zig-cache/fresh-grid.bin
just aot-grid-bench bench/pi_leibniz.lua leibniz 50000000 5000000 3
```

The first command takes source, declaration name, certificate limit, actual
unsigned input and a fresh image path. It returns binary64 bits, **not** the
printed output of a whole program. The argument denotes a declaration, not a
lookup in an environment that could have rebound it. The real parser and
bytecode compiler validate the chunk. Neither host calls nor argument parsing
are executed. Only a closed, synchronous, single-argument local function is
specialized. Renaming, regrouping locals, swapping commutative operands and
changing constants do not select a different backend. No name or source hash
participates in legality. This is one explicit lowering, not a ranked choice.

## What the instructions require

| Operation | Proof | Counterexample and recovery |
|---|---|---|
| Erase the source loop and locals | One assignment per state cell, symbolic reads in source order, no calls, captures or visible stores. Return observes only the sum with optional positive scale. | Printing a partial sum or flipping before the read: reject before emission. |
| Shift/mask trip count | Index starts at zero, advances by one, strict `<` against the parameter. A checked u32 argument bounds all updates. | Fractional or negative arguments cannot use this ABI. A future caller must guard before converting and resume at entry. |
| Signed packed denominators | Positive integral affine coefficients, endpoint fits signed 32 bits. All intermediate integers are exact in binary64. Four lanes alternate signs, 32 terms preserve phase. | A varying amplitude, fractional stride or unsafe endpoint rejects; do not substitute reciprocal multiplication. |
| Prefix, translation and `vpaddq` | After two terms, derive the positive normal exponent and midpoint bias. Check each subsequent ordered sum and biased term stay in that binade. Differences of bits then count grid units. Modular accumulation and bias removal preserve the final bits. | Changing intercept from 1 to 3 at stride 2 crosses a boundary. Reject rather than translating across unequal spacings. |
| Deferred correction | At each unequal increment require ±1 and the adjacent bias to give the ordered increment. Emit signed deltas and indices, never partial answers. Apply only indices strictly below the packed endpoint. | At k=6 the ordinary even translation is one unit low. Reject on any unproved discrepancy or more than 256 corrections. |
| Tail and return | The prefix plus packed count is even; resume with positive numerator. Short calls start at zero. Scalar division and addition retain separate rounding. | Reject a changed MXCSR control state or input beyond the certificate before entering native code. Sticky flags are outside the ABI. |

`Kernel.run` is the checked boundary; the raw image alone does not guard its
caller. Compilation and execution require Linux x86-64 AVX2. The injected
allocator owns assembler scratch; executable pages use the registered W^X
mapping. The compiler never reads the witness, links a submission or runs an
external assembler. Only `just aot-source-test` builds the independent GAS/ld
oracle, with aligned data at offset 448, then compares all 1,152 bytes. At
50M the image SHA-256 is `40d806b7225848ebf251a1588454d0d54f0b2fd487b12e1813d948b17572a488`.

## Compilation budget

Prediction before measurement: the bounded proof scan dominates at large
limits. It is one pass, O(limit) time and fixed scratch (256 events, no
per-term allocation); the offline driver refuses limits over 50M. On the
9900X, CPU 3, Safe build, 11 source-in-memory to registered-code compilations
per row, monotonic ms excluding execution and destruction:

| Certified limit and input | Corrections | Min | Median | Max |
|---:|---:|---:|---:|---:|
| 50k | 22 | .109 | .119 | .417 |
| 5M | 36 | 8.517 | 8.729 | 12.369 |
| 50M | 46 | 82.238 | 83.065 | 86.537 |

At 5M the measured native bodies cost about 0.20 versus 0.40 ns/term for
packed grid versus ordered AVX. That difference is about 1 ms per call.
Against an already available ordered body, roughly nine calls are needed to
recover the 5M compilation, or 84 for the 50M certificate at the same input.
These are planning estimates from separate runs, not matched JIT timings.
There is no profiling, invalidation or recompilation in this driver. A JIT
would additionally owe dispatch, guards, exits, retries and any profiling;
the scan does not pay for a single such call. Next [reduce time to this same image](README.md#time-to-the-same-code)
from the `334fe17b` AOT baseline. Record which proof steps fit tighter budgets
and what a JIT could reuse. Online parity checks with replay would change the
kernel; price them against ordered accumulation separately afterwards.
