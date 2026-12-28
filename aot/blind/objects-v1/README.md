# Local object costs

No invitations. The registry rejects provider launches. Baseline only;
no library object or candidate code belongs in an emitted executable.
The [contract](TASK.md) fixes the caller; the [judge](judge.zig) uses a
FIFO mark oracle, inverse permutation, closed-form hit values and direct
field gathers. Reuse the existing isolated Zig build, ABI inspection,
process limits, pinning and score reduction. Tests include a wrong control,
two seeds, both endpoints and all eight interior powers of two.

## Bounds before transfer

For a variable free-list permutation every link but the last determines a
subsequent address, n-1 dependent loads in the ordinary scalar linked-list
model. The judge requires n indices and distinct initialized fields. This
is not a lower bound on a virgin slab bump: consecutive objects need only
a checked cursor update. A shuffled list should make slab locality visible.

A field lookup must distinguish all n arbitrary 32-bit low words in the
worst case; at least n selected field reads in the direct scalar gather
model. Hot repeated indices need fewer independent cache lines. A hash
miss with linear probing must inspect the uninterrupted probe chain through
the first empty slot in the absence of a secondary index. At half load the
worst cluster is still n/2; predictable collision sets require a stronger
mixer or a bounded alternative for general user keys. The packet multiplier
is not a recommendation for generated code.

With arbitrary reachability and no summary, each reachable outgoing edge
can be the only path to another object. At least one inspection of each
reachable pair and n output words are required in the worst case. A one-bit
visited mark per node prevents repeated enqueue, and reusing the link field
makes the traversal iterative without another allocation. The sparse case
still pays for the required output, so it is not a measurement of tracing
alone. None of these bounds establishes optimality on the full ISA.
## Measurements, 2026-12-28

Five `just trial-score objects-v1 aot/blind/objects-v1/entry.zig <fresh>
intrusive control <fixed-seed> 3` runs. Median of five process medians in
ns/node. Raw records, disassembly, ranges and Mahina reduction in
`../sieve-v2-trial-runs/objects-v1-local/`. No providers or generated
Mahina programs here. The 64-node samples include a substantial fixed
cost; none of these numbers describes complete allocation or collection.

n | sequential | shuffled | gather | hot | mixed | miss | chain | branch | sparse
---:|---:|---:|---:|---:|---:|---:|---:|---:|---:
64 | 2.66 | 2.66 | 1.58 | 1.56 | 2.34 | 2.50 | 2.67 | 3.28 | 2.05
128 | 1.95 | 1.95 | 0.87 | 0.94 | 1.65 | 1.65 | 2.04 | 2.66 | 1.10
256 | 1.61 | 1.84 | 0.55 | 0.86 | 1.29 | 2.27 | 1.64 | 2.62 | 0.90
512 | 1.62 | 1.72 | 0.64 | 0.63 | 1.74 | 1.88 | 1.80 | 2.37 | 0.64
1024 | 1.45 | 2.21 | 0.31 | 0.50 | 1.78 | 2.12 | 1.60 | 2.61 | 0.54
2048 | 1.41 | 2.48 | 0.29 | 0.42 | 2.42 | 3.22 | 1.43 | 2.86 | 0.48
4096 | 1.35 | 2.84 | 0.47 | 0.39 | 2.71 | 4.97 | 1.64 | 3.14 | 0.42
8192 | 1.26 | 3.34 | 0.45 | 0.35 | 2.98 | 4.61 | 1.59 | 3.38 | 0.43
16384 | 1.32 | 4.01 | 0.53 | 0.35 | 1.96 | 1.96 | 1.44 | 3.55 | 0.43
32768 | 1.37 | 6.28 | 0.68 | 0.35 | 2.26 | 2.15 | 1.55 | 4.91 | 0.41
At 32768 nodes, a shuffled free list costs 4.6 times a consecutive one.
Use bump allocation within fresh slabs and rebuild free lists in slot
order, not arbitrary release order. Iterative marking bounds stack use,
not latency: the branching graph costs over three times the chain there.
The miss series is not monotonic; the modulus and collisions matter. These
measurements do not compare load factors, slab sizes or heap policies.
A JIT could use the same contiguous fast path only with a precise side-exit
map for replenishment and an intact object state at that exit. No JIT change.
