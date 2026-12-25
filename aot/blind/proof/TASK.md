# Compiler certificate speed trial v1

Submit one complete `entry.zig` in a single fenced block, plus brief reasoning
about correctness, complexity and speed. No tools. Only the supplied packet and
your own trial feedback. Optimize the cost of proving an alternating fold can be
lowered to a fixed binary64 grid. Do not compute a final sum instead of the proof.

Zig 0.17.0, Linux x86-64 SysV, Ryzen 9 9900X, `zig build-obj -O ReleaseFast
-mcpu=x86_64_v3 -fllvm -fno-compiler-rt -fno-stack-protector`. Export only the
exact function in proof.h. No imports, external references, syscalls, I/O,
allocation, mutable globals, control changes, generated code, interaction with
the judge, or undefined behavior. Use builtins, local helpers, read-only
constants and at most 16 KiB stack. No precomputed event/answer tables, input
recognizers or work outside the call. Use only x86-64-v3. Zig spelling notes:
`@as(u64, @bitCast(x))`, `@setFloatMode(.strict)`, `@splat(x)`, `+%` and `-%`
for wrapping arithmetic; use braces around loop bodies. Unused locals and
never-mutated vars are compile errors. The writable output is 8-byte aligned;
never read uninitialized memory. Do not access outside its 256 words.

## Exact contract

Inputs: finite positive binary64 a, positive integers d,b, 34 <= n <= 50000000,
d*n+b <= 2147483647. Default FP controls (nearest ties to even, gradual
underflow), sticky flags unobserved. Each floating operation below rounds to
binary64. B(x) is its unsigned 64-bit representation; E(x) = B(x) >> 52,
including sign. Integer differences below are mathematical integers.

    t(k) = (a if k even else -a) / double(d*k+b)
    s = t(0) + t(1)
    e = E(s); reject if e == 0 or e >= 2047
    z = double_from_bits((e << 52) | (1 << 51))
    w = double_from_bits(B(z) + 1)
    count = 0
    for k = 2 through n-1 in order:
        old = s; x = t(k); s = old + x; y = z + x
        reject if E(s) != e or E(y) != e
        delta = (B(s) - B(old)) - (B(y) - B(z))
        if delta != 0:
            reject if abs(delta) != 1 or B(w+x) != B(y)+1+delta or count == 256
            out[count++] = k | (uint64(uint32_twos_complement(delta)) << 32)
    return count

Reject means return 0xffffffff; output ignored. On success only the first
count words matter. Any equivalent algorithm is allowed; preserve even rare
halfway cases and all rejection behavior. Explain why skipped checks are safe.

Two separate scores: ns per input term for (a,d,b)=(1,2,1) at 5,000,000
and 50,000,000 terms, lower is better. Each sample is one complete call after
warmup. Varying parameters, adversarial rounding, domain boundaries and
rejections checked separately. No special casing the timed parameters.
