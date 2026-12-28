# Native object operations v1 — local controls only

Linux x86-64-v3, C ABI, no imports or external state. All arrays disjoint.
Count n is a power of two 64 through 32768. Input: n initialized 32-byte
nodes and n request indices. Caller owns storage; no syscalls, heap allocation,
recursion, unbounded stack or access outside it. All modes produce n output
u32s and a u64 sum of those outputs. Except as specified, preserve inputs.

0. Allocate n objects from a size-class free list headed by requests[0].
Follow link (n terminates the permutation); output each popped index and
initialize its mark to 0 and field to the allocation ordinal.
1. Gather the low 32 bits of field at each requested object index.
2. Probe a half-full hash map. Nonzero key k starts at (k * 2654435761)
mod n, with linear probing and wrap. Requests are keys. Output the low 32
bits of field on hit, zero on miss; key zero is empty.
3. Mark the graph from requests[0] (n is null), following left and right,
including cycles and shared children. Initially zero marks. Output final
marks, exactly one for reachable nodes, zero otherwise. May overwrite link.

Measure all sizes separately. Anchor modes use sequential free lists,
random gathers, mixed hit/miss probes and cyclic chains. Additional modes
use shuffled allocation, repeated fields, misses, branching graphs and
sparse live subsets. Measure ns per submitted node, including output and
checksum, excluding initialization and checking. 13 samples after warmup.
A control is a measured reference, never code linked into the compiler.
