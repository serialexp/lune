# Validate one argument v1

Submit one complete `entry.zig` in a fenced block, with brief notes on
correctness and costs for all paths. No tools or outside material. Use only
this packet and your own trial feedback.

Implement utf8.h. Return exactly 1 if the NUL-terminated argument is valid
UTF-8 and 0 otherwise. The input is immutable and can be unaligned. It
contains 0..131071 nonzero bytes followed by exactly one NUL. No reads outside
that range, even on a mapped page. Accept precisely the shortest UTF-8
encodings of sequences of Unicode scalar values (exclude surrogates, allow
noncharacters); reject malformed or truncated sequences. Empty is valid.

Linux x86-64 System V, Ryzen 9 9900X. Zig 0.17.0 `build-obj -O ReleaseFast
-mcpu=x86_64_v3 -fPIC -fllvm -fno-compiler-rt -fno-ubsan-rt -fno-stack-protector`.
Export only `utf8`. No imports, external symbols, allocation, syscalls, I/O,
undefined behavior, FP control changes, generated code, timed-case detection,
persistent mutable state or judge interaction. Only x86-64-v3. At most 64 KiB
stack and 64 KiB allocated static data including unwind data. Source <= 1 MiB.
Isolated compilation and judging each have 512 MiB and 10 CPU seconds.

Minimize ns/call separately over ten lengths floor(131071*i/9), i=0..9,
with varied ASCII and multi-byte sequences, plus short ASCII, private mixed
lengths with two-, three-, four-byte and mixed valid sequences, early error,
late error, and truncation. Each region has 32 inputs, one warmup, 13 timed
batches reusing inputs with results stored inside timing and verified outside.
Additional correctness cases are untimed.
