# SmallArray — first packed reference, 2026-12-23

**The best round trip did not come from picking the widest swap.** It came
from making the producer, both swaps and the consumer agree about where one
memory access ends and the next starts. This is a target for a specific
materialized workload, not a lower bound or a table benchmark.

## Evidence

[Raw samples and emitted bytes](ryzen-9900x.txt) from the code in this commit
(parent `d9c13e6`), Zig 0.17.0 ReleaseFast `-mcpu=native`, Linux x86-64,
Ryzen 9 9900X, logical CPU 3, MOVBE/SSSE3/AVX2/AVX-512 available. See the
[method and reproduction commands](README.md#running-the-packed-experiment).
Medians in ms of thread CPU time, 13 samples per cell. The machine was shared;
thread time excludes descheduling but not SMT contention or clock changes.
Compare within each group first. Groups run sequentially, so small differences
between groups are not evidence of a win.

| Materialized round trip | 50k | 1M | 1M min–max |
| --- | ---: | ---: | ---: |
| Scalar loop, original byte update and whole compare | 0.648 | 13.069 | 11.41–13.24 |
| `split10`, same driver | 0.523 | 10.402 | 10.28–10.98 |
| `split10`, split comparison | 0.501 | 10.721 | 10.07–11.24 |
| `split10`, split comparison + word update | 0.327 | 7.093 | 6.52–8.37 |
| `split10`, matched comparison + word update | 0.167 | **5.000** | 3.12–5.94 |
| `tail10`, matched comparison + word update | 0.522 | 10.612 | 10.35–11.46 |

The baseline / best median ratio was 2.61× at 1M. A preceding run under
heavy build load gave 13.36 / 5.64 ms (2.37×). Treat the size of the gain
as provisional. Both runs picked the same combination at both round counts.
The unchanged Mahina board returned 981878781 and 20553769 respectively at
50k and 1M. The harness checks these and compares all 42 bytes every round.

**Callable payload only:** at ten words `reverse10`, `tail10` and `split10`
were effectively tied (1.379, 1.381 and 1.381 ms per million calls). Scalar
was 3.296 ms. Independent throughput is not round-trip latency. The general
SSSE3 loop led at 4, 7, 9 and 11 words; AVX2 led at 8, 16, 32, 256 and 65535.
The straight-line ten-word variants deliberately fall back to scalar elsewhere.
This fixed-size sweep does not justify a general dispatch threshold.

## Work backwards from the winning combination

The mapped routine is called twice, once in each direction. Disassembly of
`split10` (Intel syntax, explicit sizes implied by registers):

```asm
cmp     rdx, 10
jne     scalar_fallback
mov     eax, [rsi]
bswap   eax
mov     [rdi], eax
mov     eax, [rsi+4]
bswap   eax
mov     [rdi+4], eax
movdqu  xmm0, [rsi+24]
pshufb  xmm0, [rcx]
movdqu  [rdi+24], xmm0
movdqu  xmm0, [rsi+8]
pshufb  xmm0, [rcx]
movdqu  [rdi+8], xmm0
ret
```

- **Before decode:** the original byte update immediately precedes a wider
  load. The winning driver instead stores `(left & 255) | 0x01000000` as a
  little-endian dword at wire offset 2. This writes exactly the bytes
  `[left % 256, 0, 0, 1]`. It requires the last three bytes to be invariant,
  writable and unobserved during the update. A different initial word or an
  alias that mutates those bytes invalidates the constant.
- **Both swaps:** the first load is now the width of the preceding store.
  The aligned constant at `rcx` reverses bytes within each four-byte lane.
  Loads and stores themselves may be unaligned. Exact lengths, dense storage,
  unsigned ranges, no holes, disjoint buffers and stable addresses are
  preconditions; the driver validates the count, not arbitrary table semantics.
- **After encode:** disassembly of the Zig caller confirms two indirect calls,
  header checks, two dword comparisons and two 16-byte regions. The original
  whole-buffer equality used overlapping 32-byte loads across store boundaries.
  The improvement is consistent with better store forwarding, not a hardware
  counter measurement. The same caller with `tail10` is much slower: moving
  the first two words into a vector breaks that agreement.

For a future compiler, preserve facts about adjacent stores and their consumers
across calls. Do not bake in ten, the board's low bytes or this CPU's winning
width. Keep an independently callable kernel separate from any later proof
that removes intermediate buffers altogether.
