# Parse one argument v1

Submit one complete `entry.zig` in a fenced block, with brief notes on
correctness and costs for all paths. No tools or outside material. Use only
this packet and your own trial feedback.

Implement number.h for every immutable, unaligned NUL-terminated string of
0..131071 nonzero bytes followed by one zero; no reads outside this range.
Trim leading/trailing ASCII 9..13 and 32. Accept one optional leading `+`
or `-`. Integer syntax: decimal digits within signed 64-bit range after sign,
or `0x` followed by hexadecimal digits (wrap modulo 2^64 including sign).
Return kind=1 and integer bits. Otherwise try a floating numeral:

- Decimal or 0x-prefixed hexadecimal mantissa containing at least one digit
  and optionally one point anywhere. Optional exponent (`e` for decimal,
  `p` for hex), optional exponent sign, then one or more decimal digits.
  Scale by ten or two respectively to that exponent. Case insensitive.
- Decimal integer overflow is a floating numeral. Round the mathematical
  value once to IEEE binary64, nearest ties even including subnormal,
  signed zero and infinity. Return kind=2 and the binary64 bits.
- Every other string (including nan, inf, underscores, internal whitespace,
  missing digits and trailing junk) returns kind=0, bits=0.

Linux x86-64 System V, Ryzen 9 9900X. Zig 0.17.0 `build-obj -O ReleaseFast
-mcpu=x86_64_v3 -fPIC -fllvm -fno-compiler-rt -fno-ubsan-rt -fno-stack-protector`.
Export only `number`. No imports, external symbols, allocation, syscalls, I/O,
undefined behavior, FP control changes, generated code, timed-case detection,
persistent mutable state or judge interaction. Only x86-64-v3. At most 64 KiB
stack and 64 KiB allocated static data including unwind data. Source <= 1 MiB.
Isolated compilation and judging each have 512 MiB and 10 CPU seconds.

Minimize ns/call separately over ten lengths floor(131071*i/9), i=0..9,
with varied private whitespace, digit, fractional and invalid inputs, plus
short integers, signed boundaries, hexadecimal, fractions, exponents,
rounding boundaries, invalid strings and mixed private lengths. Each region
has 32 inputs, one warmup, 13 timed batches reusing inputs with results stored
inside timing and verified outside. Additional correctness cases are untimed.
