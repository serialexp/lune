# Native codec trial v1

Return one source file, `entry.c` (include "codec.h") or `entry.S` (GNU
assembler), implementing all three functions in the accompanying header.
Export only the three named functions; give helpers internal linkage.
Also return a short note on your assumptions and the ideas worth testing.
Do not fetch outside material. Only use this packet and your own trial feedback.

Target: Linux x86-64 System V, AMD Ryzen 9 9900X, GCC 13.3.0, `-O3 -std=gnu17
-march=x86-64-v3 -fno-lto -falign-functions=64`. Use only that ISA level.
No build directives changing the flags, dependencies, external calls except
memcpy/memmove/memset/memcmp, system calls, I/O, allocation, mutable global
state, constructors, or interaction with the evaluator. Preserve the ABI.
All buffers are disjoint, valid only for the indicated extent, with natural
alignment (one byte for wire/out). Never access beyond them. No undefined
behavior. Return 1 on success and 0 on failure.

## Callable codec

The wire consists of a big-endian unsigned 16-bit count followed by exactly
that many big-endian unsigned 32-bit integers. `values` is a native array of
`count` unsigned 32-bit integers. `decode` requires a complete header, matching
count and exact wire length. `encode` requires a representable count and exact
wire length. Check all lengths before any writes; failure leaves the destination
unchanged. Support empty arrays and all counts through 65535. Never modify inputs.

Known answer: `00 02 01 02 03 04 ff ff ff ff` corresponds to `[16909060,
4294967295]`. `00 00` is valid for zero words. `00 01 00` is truncated.

## Materialized round trip

One call performs one complete iteration. `wire` contains a valid ten-word
message (42 bytes), `values` has ten slots and `out` has 42 bytes. Payloads
are arbitrary. `left` is positive and `*checksum` is in [0,1000000006].

1. Set wire byte at zero-based offset 2 to `left % 256`, preserving all others.
2. Decode the message, writing all ten values to `values`.
3. Encode those values into `out`, including its header.
4. Check equality of the entire input and output. On mismatch return 0.
5. Set `*checksum = (*checksum + values[0]) % 1000000007` using exact arithmetic.

You control the inside of this function. It need not call the other two, but
must perform both transformations and comparison every call. Both destinations
are observable. No precomputed answers or assumptions about previous calls.

## Measurement

Separate translation units; no link-time optimization. Callable score: sum of
median ns per decode and per encode (also reported separately), ten words.
Round-trip score: median ns per iteration. Lower is better. Report both at
50,000 and 1,000,000 calls. Each batch starts from words 1 through 10, checksum
zero; `left` counts down from batch size to 1. Callable inputs are independent
of outputs. One warm-up batch, then 13 samples of thread CPU time on a pinned
core. Correctness checks include other inputs, lengths and alignments. Results
remain provisional pending manual review of source and generated code.
