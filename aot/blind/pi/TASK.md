# Native Leibniz trial v1

Return one source file, `entry.c` (include "pi.h") or `entry.S` (GNU
assembler), implementing `leibniz` from the accompanying header. Export only
`leibniz`; keep helpers local. Also return a short note on your assumptions and
ideas worth testing. Do not fetch outside material. Use only this packet and
your own trial feedback.

Target: Linux x86-64 System V, AMD Ryzen 9 9900X, GCC 13.3.0, `-O3 -std=gnu17
-march=x86-64-v3 -fno-lto -falign-functions=64`. Use only that ISA level.
Separate translation units; no link-time optimization or build directives that
change the flags. No external calls or dependencies, system calls, I/O,
allocation, mutable global state, constructors, generated or modified code at
runtime, or interaction with the evaluator. Use only your own code, local
read-only constants and stack. Preserve the ABI; no undefined behavior.

## Callable result

`double leibniz(uint32_t n)` accepts every `n` in `[0, 50000000]`. Behavior
outside that range is unspecified. One call returns the result for exactly `n`
terms. No state is carried across calls. The required result is the **exact
binary64 bit pattern** from this ordered computation:

```
sum = +0.0
sign = +1.0
for integer k = 0 .. n-1 in increasing order:
    denom = (2.0 * binary64(k)) + 1.0
    term = sign / denom
    sum = sum + term
    sign = sign * -1.0
return sum * 4.0
```

Each floating-point operation rounds separately to binary64, round to nearest,
ties to even. This specifies the result, not an instruction sequence: any
implementation provably equivalent for the full domain is permitted. In
particular a real-number approximation or reordering that changes even one
returned bit is not equivalent. Do not key off the scoring inputs or use a
table of prerecorded results for `n`. Examples in hexadecimal floating-point
notation: `n = 0` gives `+0x0p+0`, `n = 1` gives `0x1p+2`, and `n = 2` gives
`0x1.5555555555556p+1`.

On entry, MXCSR is `0x1f80` and the x87 control word is `0x037f`: round to
nearest, all FP exceptions masked, FTZ and DAZ off, and no pending exception
flags. Preserve both sets of control bits on return. Sticky FP exception flags
may change; they are not part of the result. The default x87 precision control
is not permission to return an extended-precision evaluation of the recurrence.

## Measurement

The caller checks bitwise correctness for small, boundary, varying and measured
inputs, and checks FP controls. For each of 50,000 and 5,000,000 terms separately,
one warmup call is followed by 13 thread CPU time samples on a pinned core.
Each sample times one complete call with a runtime `n`, including call/return
but excluding FP setup, result checking and the oracle. Score each size
separately as median elapsed nanoseconds divided by `n` (ns per term). Results
are provisional pending source and generated-code review.
