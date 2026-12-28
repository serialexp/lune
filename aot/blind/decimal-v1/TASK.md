# Signed decimal output v1

Submit one complete `entry.zig` in one fenced block, plus brief notes on
correctness and costs for all paths. No tools or outside material. Use only
this packet and your own trial feedback.

Implement decimal.h. For every signed 64-bit integer and unsigned 8-bit
width, write the minimal ASCII base-10 representation (zero is `0`, negative
sign only for negatives), left-padded with spaces to at least width bytes.
Write backwards from exclusive end, returning the address of the first byte.
No terminator. Only the exact result range may be written. Do not read any
caller memory. End may be unaligned. All setup must be inside the operation.

Linux x86-64 System V, Ryzen 9 9900X, Zig 0.17.0 `build-obj -O ReleaseFast
-mcpu=x86_64_v3 -fPIC -fllvm -fno-compiler-rt -fno-ubsan-rt -fno-stack-protector`.
Export only `decimal`. Position-independent machine code required (including
constant references). No imports, external symbols, persistent mutable state,
allocation, syscalls, I/O, undefined behavior, FP control changes, generated
code, recognition of timed cases or judge interaction. Only x86-64-v3. At
most 64 KiB stack and 64 KiB allocated static data including unwind data.
Source <= 1 MiB. Isolated compilation and judging each have 512 MiB and
10 CPU seconds.

Minimize ns/call separately in each region. Ten evenly spaced signed values
including both extrema (floor interpolation), zero, mixed private full-range
values, mixed magnitudes near powers of ten and short values [-9999,9999],
each with widths 0, 8 and a private varied width. Ten separately timed
widths floor(255*i/9), i=0..9, with private full-range values. One warmup
and 13 timed batches per region, 256 calls per batch, same inputs, separate
outputs, return pointers stored inside timing and verified with all bytes
outside. Additional correctness cases include every width and transitions.
