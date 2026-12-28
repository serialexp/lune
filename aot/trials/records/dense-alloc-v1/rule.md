# Dense allocation v1 — joint Gate 5A and Gate 6 admission

Base f15da359. The two candidate.tsv files are identical. Allocation owns
14 dense_alloc* inventory deltas only. The [loop transfer](../dense-loop-v1/rule.md)
owns the other 324, including dispatch, visibility and three SSE helpers. That report gives
the common protocol, all common rows and regressions, per-input Safe/Fast
compile profile, differential coverage and incomplete pre-admission gate.
Freeze #9 (`bc671477…`, `candidate.tsv` `82342cfb…`) passed independent unseen private scoring on both cohorts (`dense-alloc-v1`: 23/23 checks, 8 timed + 15 boundaries, 0 JIT losses, 0 private previous regressions; attestation commit `c0501d9b14e5f0d58d3a56c4a8093218b0c41543`, `private.sha256` `453c98d2…`, `private.tsv` `fde9f665…`) and is sealed jointly with `dense-loop-v1`. Freeze #2
compiled 21/23 allocation cases (all seven timed cases beat the JIT) but
refused both ping-pong cases. Freeze #3 uses the same allocation policy,
with same-edge distinctness and completed-fill proofs in the loop transfer.
Freeze #3 had 22 combined refusals and one loop JIT loss. Freeze #4 keeps
the same allocator; the collective branch proof preallocates only on complete
fills, and strict overwrites and equal-length point copies cannot grow a table.

Freeze #4 (`rejected-4/`) compiled 21/23 allocation cases with seven timed
wins, but two swaps still declined. Freeze #5 extends the overwrite proof
across equal-length arithmetic points without a new allocation policy.
Sustained local int/FP swaps: 5.25/3.66×; medium 3.10×, single 3.40×,
growth 2.66×. No private claim. See the loop report for validation, the
same-image Gate 6 trial and the formatting/ledger constraints.

Freeze #5 (`rejected-5/`) passed 23/23 allocation cases; the joint candidate
still declined six loop helper cases. Freeze #6 retains the allocation policy,
transfers prefix and alias proofs through clones, and restores borrowed
stream registers on the cold growth failure path. `six-oom.log` verifies
status 1, prior output and store-line diagnostics under a 1 MiB address
limit. `final6-*` sustained helper 6.14–7.70×, growth 2.55×, medium 2.61×,
integer/float swaps 5.33/3.67×. Both cohorts require new private scoring.

Freeze #6 passed all 23 allocation cases without JIT losses, but the joint
loop candidate lost two modulo timings. Freeze #7 (`rejected-7/`) passed 90/90
parity (23/23 allocation, 0 JIT losses; 9/10 timed loop workloads beat JIT),
losing one helper-function exact-fill swap workload. Freeze #8 (`rejected-8/`) passed 90/90 parity (23/23 allocation, 0 JIT losses;
9/10 timed loop workloads beat JIT), losing one helper swap loop whose 3-arg
`lo, hi, st` bounds came from table fields (`b.step == null` rejecting
`info.checked`). Freeze #9 keeps the same 14-delta allocator; all 6 table-field
helper swap variants now win 3.37–3.48× (and public `swap` is 98 µs warm).
One extra variable-divisor fill lost at 0.95×; see loop report. Same-image
Gate 6 `same7.9L0t5yQf/` matched 71 cases in both modes, no compile-speed
claim. Independent scoring of both presets is outstanding.

## Allocation and recovery

The allocator takes a stable descriptor, not a raw pointer saved by an alias.
One per physical site, at most sixteen, with up to four simultaneous register bases; a swap exchanges roles, not ownership.
The compiler proves nonescape, all writes within a homogeneous 1-based prefix,
and lifetime before committing. A repeated site live across a backedge or out
of its declaring loop declines. Reset scratch length at each construction.
Release mapped storage on loop completion, break and shared process exits
(including diagnostics); cleared descriptors make redundant release a no-op.
No cross-process pool, brk, external runtime or unconditional address reserve.

- A proved bound ≤512 words uses private stack storage. A zero-trip entry
  never calls the mapper. Unknown or larger extents check the upper three
  count bits before multiplying by eight. A complete unit fill asks for the
  classified extent once, on the first store or before a proved nonfaulting
  body. A conditional break invalidates that proof: grow only on demand.
- Private anonymous mappings use optional MADV_POPULATE_WRITE at 64 KiB up
  to but excluding 2 MiB and MADV_HUGEPAGE at ≥2 MiB. Advice failure cannot
  invalidate successful storage. Small sets avoid huge-page inflation.
- Keep allocated byte capacity distinct from initialized words. Growth
  consumes page slack, then uses MREMAP_MAYMOVE with geometric page growth
  and exact-size retry. Publish only on success; reload data after movement.
  Failure retains the old descriptor for cleanup and takes the OOM exit.
  The allocation test exercises zero, slack, growth with retained data,
  overflow and impossible sizes, unchanged descriptor on failure and release.
  It does not force the kernel to relocate or simulate arbitrary OS faults.

## Whole-program evidence

`../dense-loop-v1-trial-runs/score5.fqxDVPNQ/`, CPU 3, nine fresh-process
rotations and alternating compiles, JIT and tier0 VM 95d357f2…, previous
Safe db22156a…. `region-split.mah score5.fqxDVPNQ` checks both score files
per cohort. Zero JIT process losses. No matched native assembly for these
whole programs. See TSVs for spreads, other comparators and original units.

| Input | AOT warm/cold µs | JIT warm/cold µs | Peak bytes | ELF | Calls | Compile µs |
|---|---:|---:|---:|---:|---:|---:|
| tiny |52/69|258/857|196608|5756|3|339|
| empty |47/64|238/796|196608|9085|3|232|
| single |454/758|3638/4685|8400896|9086|6|257|
| quad |345/709|3262/4282|8400896|9699|15|245|
| reuse |1658/1682|85573/87353|405504|9383|99|271|
| grow |719/755|1267/2234|1966080|9625|20|255|

32-cycle RSS stays near the single 65536-word case (393216 bytes in the
loop i64 row), not the 16 MiB cumulative payload. Separate strace confirmed
32 mmap, 32 madvise, 32 munmap. Previous refused all above except scratch.
Scratch regressed 2135→5756 bytes for general classification, renderer and
error paths, 322→339 µs compile, 50→52 µs warm and 68→69 µs cold (within
spreads); 4→3 syscalls. With the common inventory/survey/sensors and unchanged
interest/random control rows there are 13 previous increases (12 public, 1
unrelated). See the loop
report for each reason; none waive the private gate or prove general speed.

## Gate 6 and possible JIT use

Same-image 12 alternating pairs per input and mode, including dynamic fill,
length-based consumption, branch-heavy 1 MiB, unsupported tail and clone
exhaustion. See the linked Gate 6 table for medians and full ranges. The
successor shortcut was inconclusive and removed. Freeze #6 grouped SSA
edge storage per join; 58 matching images in both modes, mixed timings. No compile-speed claim.
The mapper itself adds constant emitted support,
not one allocation per runtime element during compilation. Storage costs are
linear in live capacity; geometric growth has logarithmically many successful
resizes absent exact-retry pressure. No network or locks. A JIT might reuse
prefix, nonescape and stable-owner facts only with guards for table identity,
layout, capacity, movement and aliases. Recover tagged values and initialized
length before deopt; never replay a completed write or expose a stale pointer.
Mapping costs and whole-program lifetime analysis do not fit a short trace by
default. No JIT work here; broader tables and streaming effects are untrialed.
