# General decimal formatting v1

Submit one complete `entry.zig` in a fenced block, with brief notes on
correctness and costs for all paths. No tools or outside material. Use only
this packet and your own trial feedback.

Implement significant.h for binary64 bits and precision P in 1..17 exactly
as C-locale `%.*g` round-to-nearest ties-to-even. Round to P significant
digits. Use scientific form if the rounded exponent is below -4 or >= P,
otherwise positional. Strip trailing fractional zeros and a trailing point.
Exponent uses lowercase e, mandatory sign and at least two digits. Output
`0`, `-0`, `inf`, `-inf` or `nan` for specials (ignore NaN sign).
The unaligned caller output is 32 bytes; return byte count, write only
within the 32 bytes, no terminator required. No reads of uninitialized
memory. Every binary64 bit pattern including subnormals, NaNs and signed
zeros is in scope. ASCII only; no locale.

Linux x86-64 System V, Ryzen 9 9900X. Zig 0.17.0 `build-obj -O ReleaseFast
-mcpu=x86_64_v3 -fPIC -fllvm -fno-compiler-rt -fno-ubsan-rt -fno-stack-protector`.
Export only the header function. No imports, external symbols, allocation,
syscalls, I/O, undefined behavior, FP control changes, generated code,
timed-case detection, persistent mutable state or judge interaction. Only
x86-64-v3. At most 64 KiB stack and 64 KiB allocated static data including
unwind data. Source <= 1 MiB. Isolated compilation and judging each have
512 MiB and 10 CPU seconds.

Minimize ns/call separately over ten exponent fields floor(2047*i/9),
i=0..9, with private signs and fractions, plus private mixed bit patterns,
near powers of ten, exact halfway values, subnormals, special values and
ordinary magnitudes [1,10). Each region has 64 inputs, one warmup, 13 timed
batches reusing inputs with lengths stored inside timing and verified with
all output strings outside. Additional correctness cases are untimed.
Each of these 16 regions is measured independently at every P, including
P=15. The mixed-bit row for each P is also reported as its precision sweep.
