# Dense loop v1

Return one complete `entry.c` (include "dense.h") or GNU `entry.S` only,
never Zig, plus short notes on correctness, time and storage. No tools, outside
material or build directives. Export only `dense`. Linux System V x86-64-v3
only (no AVX-512), Ryzen 9 9900X, GCC 13.3.0 -O3 -std=gnu17 -march=x86-64-v3
-fno-lto -falign-functions=64, static separate link. Preserve nonvolatile
registers, stack, direction flag and FP controls (nearest-even, gradual
underflow; sticky flags ignored). No undefined behavior, persistent state,
external symbols, IO, syscalls, evaluator access, runtime code generation,
input recognition or prior answers. Source <=1 MiB, immutable data <=64 KiB,
stack including local arrays <=2 MiB; 512 MiB address space and 10 CPU seconds
per isolated stage. Input and output are disjoint, 8-byte aligned, exactly
as in the header. `cells` is a third disjoint 8-byte-aligned writable span
of n uint64 words for valid extents (otherwise inaccessible). Preserve input,
initialize **every** Result field. Write the complete final dense prefix to
`cells[0..count)` in order; do not touch the suffix or any cell on error.
No initial cell contents are defined. Whole-process output includes the
weighted digest sum(j*A[j]) over all returned cells, j starting at 1.

One call is one complete computation, including storage allocation and reuse.
All uint64 n, passes 1..4, any int64 probe, three independently tagged values.
Integer bits are two's complement int64; floats are IEEE binary64 including
signed zeros, subnormals, infinities and NaNs; nonnumeric payloads are opaque
(even a numeric string is not converted). No text parsing at this boundary.

1. Reject n if two n-element int64 buffers would overflow uint64 bytes
   (status 5), then n > 65536 (6, resource limit of this program). Otherwise
   evaluate numeric for as below. Errors return only status, other fields zero.
2. For nonnumeric first, limit or step, in that precedence order, return 1, 2
   or 3 (TypeError: `'for' initial value must be a number`, `'for' limit must be a number`,
   `'for' step must be a number`). Then reject integer zero or either floating
   zero step with 4 (ForStepZero: `'for' step is zero`). Validate even for n=0.
3. `fp=0` exactly when first **and step** are integers, else 1. In an integer
   loop keep int64 indices even with a fractional limit (e.g. 1 to n/2 by 1).
   In a float loop convert first and step to double as needed. Compare exactly
   across types, including beyond 2^53; do not round an integer limit to double.
   Ascend iff step > 0. Admit i iff i <= limit ascending, i >= limit otherwise.
   NaN comparisons fail. Add step after each body: integer overflow terminates,
   floating add rounds once to binary64. Thus 10 to 1 by NaN runs once with 10.0.
4. Allocate two private dense sequences. Initially count=0. On each admitted
   index, break if count==n, else increment count and set
   `A[count] = 3*count + (i<0 ? 7 : 0) + fp`. This explicit source break
   also bounds nonprogressing floats; no additional trip cutoff. Only the
   initialized prefix exists. For p=1..passes, fill every B[j] for j=1..count
   with `A[j] + (A[j-1] or 0) + p`, then swap A,B simultaneously. A[0] is
   absent. Read from the old buffer throughout each pass. After the final swap
   return status=0, count, fp, sum of all final A, present=1 and value=A[probe]
   for 1<=probe<=count, otherwise present=0,value=0 (nil). Exact integer results;
   the stated bounds fit signed 64 bits. Any equivalent algorithm is allowed.

Each reported region measures ns/call (13 thread CPU samples of 16 calls after
warmup, every answer checked), not ns/element. Separate sweeps include endpoints
and ten anchors per large axis, every small category and pass count, crossed
sizes, signs, types, special FP values, errors, OOB, mixed seeded holdouts and
error-to-success recovery. Also compare fresh whole processes with identical
binary input and decimal output adapters: warm and verified cold file-cache CPU,
peak RSS, total ELF bytes and syscall counts. Setup, allocation, output and
startup count there. No single pooled leaderboard. One independent first
attempt and one fresh private revision per participant, then separate synthesis.
