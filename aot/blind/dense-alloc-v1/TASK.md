# Contiguous word storage v1

Return one complete entry.c (include "alloc.h") or GNU entry.S only, never Zig,
plus short notes on correctness, time and storage. No tools, external material
or build directives. Linux x86-64-v3 (no AVX-512), Ryzen 9 9900X, SysV ABI,
GCC 13.3.0 -O3 -std=gnu17 -march=x86-64-v3 -fno-lto -falign-functions=64 -fno-stack-protector -fno-tree-loop-distribute-patterns
static separate link. Export only the three functions in the header; no imports,
CRT, libc, constructors, undefined behavior, input recognition, caller access
outside the supplied objects, runtime code generation or persistent state across
sessions. Preserve callee saves, stack alignment, DF and FP controls. Source
<=1 MiB, executable sections <=8192 bytes, immutable allocated data <=12288
bytes, writable static storage <=65536 bytes including BSS, stack <=64 KiB.

Single thread; only these raw Linux syscalls: mmap (9, anonymous private RW,
no fixed address), munmap (11), brk (12), mremap (25, optional MAYMOVE),
madvise (28). Only manipulate your own storage. No other effects. Page size
4096. No competing break user during a session; restore the original break
on final release. Static pools, inline storage and temporary arenas are legal;
return all acquired mappings on final release, recycle or release individual
freed blocks while others live. No unbounded retention. No files or IO.

A session starts with no live buffers. Up to four disjoint, stable, 8-byte
aligned Dense descriptors, initially all zero. Allocate into an empty descriptor.
On success return OK, set count and supply count contiguous writable uint64_t
words aligned to at least 8, disjoint from all other objects. Initial contents
unspecified. Zero count succeeds without syscalls, leaving the descriptor zero.
Grow from any count (including zero) to a strictly larger one. May relocate;
preserve every old byte. Free in any order, return OK and reset the descriptor
to all zero. Free of zero is a no-op without syscalls. Private fields are yours.

All uint64_t counts. Check count*8 before rounding or allocation: if it would
wrap return OVERFLOW, otherwise if storage cannot be acquired return OOM.
On failure preserve the descriptor and all live data, no leaks. Never fail
requests with <=32 MiB total live requested storage under the stated limits.
Do not artificially cap larger requests. 512 MiB address space, 10 CPU seconds
per isolated stage. Correctness includes huge requests, forced OOM, recovery,
seeded mixed lifetimes, page boundaries and arbitrary growth increments.

Time complete allocate, fill, digest, release sessions (13 thread CPU samples
after warmup) including 0..1048576 words, single and concurrent buffers,
sequential reuse through 32 cycles and incremental growth by one word through
262144. Endpoint and interior sweeps, crossed sizes and seeded mixed regions
reported separately. Also compare fresh standalone processes with identical
argument and decimal output adapters, warm and verified cold CPU, peak RSS,
stripped image bytes and syscall counts. One independent attempt and one fresh
private revision per participant, then separate synthesis.
