# Dense allocation — Gate 4, not compiler admission

## General limits and fixed caller

The descriptor must distinguish empty, live and failed operations, provide
writable disjoint contiguous storage and keep every old byte on successful
growth or failure. At fixed Linux page size 4096, n words span at least
ceil(n/512) base-page equivalents. This is not a lower bound on page faults,
RSS counters or zeroing instructions. Initial contents are unspecified. Neither
copying the old data nor moving the pointer is mandatory. In particular, a
successful mremap can transfer page tables, and an arena can reserve virtual
space long before physical use. No universal syscall bound above zero holds
for small sizes. With no external writable storage, more than the permitted
static and inline capacity needs an acquisition and a final release, at least
two OS operations per empty-to-empty session. A stack local cannot remain
live across caller use. Sequential sessions cannot retain a mapping. An
exclusive break owner must restore the original break. Zero requires no calls.

The fixed standalone caller writes and rereads all words, so one buffer of
1048576 words has at least 8 MiB of stores and 8 MiB of loads. Four such
buffers require 32 MiB each direction. Each of two ping-pong passes also reads
both buffers and writes one. At sustained S store and L load bytes/cycle an
optimistic floor is max(stored/S, loaded/L) cycles. At hypothetical S=64,
L=128, four-large alone needs at least 524288 cycles, before first touch,
allocation, loop and output. This is a resource model, not measured bandwidth.
The append caller makes one ABI call per word with a returned descriptor on
the next dependency path. The production compiler need not retain this ABI.

## Finite growth search

[search.zig](../../../bounds/dense-alloc-v1/search.zig) exhausts a restricted
one-mapping family: one-word appends to 262144 words, successful first reserve
of 1,2,4,8 or 16 pages and one fixed integer growth factor 2,3 or 4, MAYMOVE,
no copies, advice or static pool. Remap only when full. Minimize memory calls
including final unmap, then sum unused capacity in words after each append.
All 15 policies are materialized as capacity sequences. Cross-check a literal
simulation with independent arithmetic interval sums at all ten growth anchors.
At most 16×4²=256 pages after two remaps, short of 512. At three remaps only
8×4³ and 16×4³ suffice (16×3³=432). The former is never larger and strictly
smaller initially. Unique minimum **five calls, 20619067392 slack word-steps**.
This is not peak RSS. A 512-page initial reserve could achieve two calls
outside this grammar; feasibility alone says nothing about memory trade-offs.

[swap.mah](../../../bounds/dense-alloc-v1/swap.mah) materializes the witness
from the pinned assembly: reserve 32768 B on small first growth, then shift
by two at page capacity. Exact retry remains on pressure. Disassembly and all
ten growth traces checked: one mmap, three mremaps, one munmap at maximum,
plus execve/ioctl/write in strace. Zero call gap in the grammar, three over
the unconstrained two-call floor. Despite six fewer remaps than own, paired
maximum growth was **26479.5 ns slower** (AB +33412, BA +25357.5); versus
Codex R2 +276703 ns, all 16 slower. Process spreads overlap own. A call
minimum is not a speed minimum. No claimed universal fastest allocator.

## Controls

Every control passed the unchanged judge and matched all 49 CLI regions with
zero median warm/cold JIT losses. All blocks serial CPU 3, no overlapping
measurements. Five process medians of 13 callable sessions; separate three
cold/warm pairs with verified eviction, wait4 peak bytes, stripped ELF and
strace -c. Adjacent `<name>-regions.tsv` files retain all ranges. Each
`<new>-vs-<old>.tsv` is one separately compiled block of 16 alternating AB/BA
pairs (median deltas per order and SMT activity included). Counts below mean
faster/slower/split in both orders, not a pooled score or significance test.

| Change | Parent | text/immutable/writable B | ELF B | faster/slower/split |
|---|---|---:|---:|---:|
| witness | own |321/0/0|15264|17/10/22|
| huge | own |296/0/0|15232|16/12/21|
| prefault | own |296/0/0|15232|33/13/3|
| break | own |492/0/8|15560|3/38/8|
| nosmall | synthesis |2684/336/64|18328|18/14/17|
| nohint | synthesis |2777/336/65536|18424|1/47/1|
| tight | synthesis |2841/336/65536|18488|0/25/24|
| release | Claude R2 |4097/512/64640|19920|4/19/26|
| discard | Claude R2 |4233/512/64640|20048|13/14/22|

- `huge`: exact RW mappings with MADV_HUGEPAGE at 2 MiB and up. At 1M words
  all 16 faster than own, paired −779716 ns. Standalone 523/558 µs warm/cold,
  8396800 B and six calls vs own replay 1549/1569 µs, 8257536 B and five.
  Only +350.5 ns callable paired against synthesis here, inside the spread;
  not a speed distinction. Alignment and tail effects matter: the 349525-word
  anchor was 404948 ns, almost the 1M time. No assumption of guaranteed THP.
- `prefault`: replace that policy with MADV_POPULATE_WRITE from 64 KiB, exact
  extent. At 32 cycles −430145 ns paired vs own, 2048/2096 µs, 401408 B, 99
  calls. `break` instead reserves one exclusive break owner with mapping
  fallback and promotes on growth; +24876.5 ns paired, 2518/2608 µs, 409600 B,
  96 break calls plus three adapter calls. No compelling reason for brk.
- `nosmall`: remove synthesis's 8184-word BSS pool (GNU zero-length array,
  no positive static request can reach it). 1 word +1638.5 ns paired, three
  extra calls; 62/86 vs 54/73 µs. In return it saves 65472 B writable static
  and 160 B ELF. Fixed global mutable storage is not free or reentrant.
- `nohint`: remove only arena advice. At 1M +779580.5 ns paired. At 32 cycles
  2564/2656 µs, 409600 B, 67 calls vs synthesis 1420/1444 µs, 2109440 B,
  99 calls. `tight`: raise the lone-buffer threshold from 208 KiB to 2 MiB.
  Same 99 calls there, 2064/2152 µs, 421888 B, +643856 ns paired. Faster
  aggressive advice comes with real memory cost. Small RSS readings are
  kernel counters; see the separate smaps audit in the packet README.
- `release` disables Claude R2 caching; `discard` keeps its bounded reuse but
  adds MADV_DONTNEED on dead cached spans. Four-large has 19/22 calls vs
  Claude's 19; paired −81578.5/−51662 ns with ranges crossing zero. These
  sessions finish filling before freeing, so no timed reuse between a free
  and a later acquisition with a live anchor is guaranteed. The churn probe
  exercises that for correctness only. No evidence for inter-session caching;
  the contract forbids keeping such mappings. No general cache win claimed.

Additional witness comparisons vs synthesis, Codex R2 and Claude R2 respectively
0/48/1, 1/47/1 and 0/48/1; huge vs synthesis 1/47/1. The lowest unpaired
maximum growth among independent submissions was Codex R2 321422 ns; synthesis
367157 ns, with their paired order split. The 32-cycle independent callable
minimum was Claude R2 1273686 ns vs synthesis 1268806 ns. Do not select on a
single number. All paid entries and synthesis remain separate from controls.

## Transfer hypotheses only

Combine the dense-loop nonescape, initialized-prefix, alias and role proofs
with checked one-shot storage. Use bounded private scratch for small proven
objects; for dynamic/large proven extents use a single private anonymous
mapping per co-live region when lifetimes and disjoint offsets justify it.
Check word product, alignment and all sums **before** allocation; zero must
skip mapping. Preserve exact OOM/error ordering and cleanup on all exits.
Avoid rounding small live sets to huge pages for speed alone. Test optional
huge-page advice on sufficiently large fully touched spans; no semantic
dependency on advice or compulsory 32 MiB reserve. Keep capacity separate from
initialized length. If growth is needed, reserve geometrically with exact
retry, preserve the old descriptor on failure and rederive every interior
pointer after movement. Never move under an untracked alias. Do not infer a
generic table allocator, GC, or arbitrary failure fallback from this ABI.
No compiler code, source transfer, private validation or Gate 6 measurement
is admitted here. Both cohorts still require Gate 5 and Gate 6.

## Replay

`zig test aot/bounds/dense-alloc-v1/search.zig`; run `swap.mah <name>
<fresh-path>/entry.S` for the first four rows, `entry.c` for the others with
`./zig-out/bin/mahina`. Pinned input digests checked before materialization.
Private sibling `dense-alloc-v1-trial-runs/` retains source bytes, object.s,
sections, score-1..5.json, process-path and traces for each lane. `inspect.mah`
then `review.mah` for isolated object audit; `measure.mah` runs trial-score,
process.mah and report.mah against the shared local.2GkIRNMQ seed. `controls.mah`
uses trial-pair serially. `cross-check.mah` verifies 16 × 49 summaries, JIT
comparisons, balanced mapping traces and witness calls. No provider retries.
