# Whole-program diagnosis (not trial evidence)

[Order and scope](ORDER.md). No compiler change, no trial packet, no invitation.
These are engineering comparisons over the public case set, **not** replacements
for general Mahina semantics. Native accepts the absent argument or the finite
nonnegative decimal inputs in `../aot-open-corpus/cases.tsv`. It refuses sizes
beyond the stated diagnostic limits. No conclusion about arbitrary command lines,
NaNs, allocation failures, or performance outside the measured cases.

## Initial Zig/LLVM comparison (superseded by [assembly results](assembly.md))

### Reproduction

From the checkout root, start with a fresh directory D on the project disk,
current host `just release` VM V and whole compiler C. Save V before debug builds.
Build the diagnostic VM separately with `zig build -Doptimize=ReleaseFast
-Dcpu=x86_64_v3 --prefix .zig-cache/whole-local/v3` (host memset is not supported
by Valgrind 3.22). Use these commands with actual D, V and C paths:

```
V aot/diagnosis/profile.mah D C route_cost_matrix 32 smooth_sensor 4096
zig build-exe aot/diagnosis/route_cost_matrix.zig -O ReleaseFast -fllvm -femit-bin=D/route_cost_matrix/native
zig build-exe aot/diagnosis/smooth_sensor.zig -O ReleaseFast -fllvm -femit-bin=D/smooth_sensor/native
V aot/diagnosis/assemble.mah D route_cost_matrix smooth_sensor
V aot/diagnosis/measure.mah D V route_cost_matrix smooth_sensor
```

For each fixture F capture `V aot/diagnosis/count.mah D/F` to a listing, then run
`V aot/diagnosis/audit.mah LISTING`. Only use with this compiler and these two
fixtures after checking the annotated disassembly. Callgrind profiles use a
separate namespace with its own procfs and limited resources. Timings never use
that runner. Profile source and compile in the open `capability/host.lua`
sandbox; only the compiler gets writable staging. Measure with the open suite's
`memory/measure.c` inside that same published sandbox, CPU 3. Compare stdout,
status and empty stderr with tier 0 for every case. Historical first-two.tsv used four rotating orders on the
default, one parity check per other input. Times are process CPU (user+system),
not elapsed or isolated loop timings; RSS is Linux wait4 ru_maxrss.

## Dynamic work

Callgrind counts guest instructions, not micro-ops. Remove the inclusive cost
following each calls= record; reconcile exclusive totals with the file summary.
The VM's anonymous executed code (`ob=???`, calls from VM to mmap'd code) is a
proxy for native trace instructions including entry and exit glue; not total JIT
cost. AOT is the entire image. Attribute using ELF entry 0xb0 and observed load
base 0x108000. `miss` rows are outside decoded ranges (startup padding/data or
prebuilt leaves); inspect before interpreting. Categories overlap: don't add them.

| fixture | AOT Ir | VM incl JIT Ir | anonymous Ir | body tag cmp | probes | boxed table reads | frame tag reads | tables | mmap | indirect calls |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| route 32 | 7454506 | 7362815 | 1896497 | 1006322 | 73688 | 68608 | 456870 | 1 | 10 | 0 |
| sensor 4096 | 6766610 | 7224000 | 3129868 | 696402 | 86046 | 57344 | 282650 | 2 | 5 | 0 |

The body compares count includes tag checks for nil keys, normalization, empty
buckets, values, loop and arithmetic dispatch; excludes shared probe internals,
GC, startup and leaves. Each normalization is preceded by a nil test. Frame reads
are explicit integer-register loads of the tag half of a 16-byte frame slot,
not comparisons with memory. A boxed table read loads the value tag and payload;
probe count is execution of the shared SplitMix seed, including rehash and length.
Table creations are tag-6 publications; mmap counts also include backing growth.

Route initializes every index of an n×n matrix. On the guarded range 0..4096,
row offsets fit; weights and stored distances are 0..1000000, candidates at most
2000000, and all checksum terms and sums fit i64. The diagonal is zero and costs
nonnegative, so skipping i=k does not alter the via row. All 68608 element reads
(32² + 2×32³ + 2×32²) can use a single unboxed allocation. The sensor's two
seven-element arrays are initialized before use; both wrapping indices stay in
1..7. The weights are symmetric, and every tap and sample is integer. All 57344
reads (2×7×4096) can use local fixed storage; floor division must round down even
for negative sums. No identity escapes. Thus all probes and boxed element reads
are avoidable, all three table headers unnecessary. Arg parsing still has real
run-time alternatives: retain input classification and range guards, not a
per-iteration dispatch. A faster general allocator cannot remove the repeated
checks or lookups.
## Whole processes

[Raw samples](first-two.tsv), historical `native` = Zig/LLVM: fixture, input, rotation, engine, CPU µs, peak KiB.
All seven listed input cases agreed. Defaults, medians of four, CPU ms / peak KiB:

| fixture | Zig/LLVM | AOT | JIT | tier 0 |
|---|---:|---:|---:|---:|
| route 244 | 3.603 / 648 | 276.334 / 6094 | 39.547 / 6532 | 252.990 / 4300 |
| sensor 1234200 | 13.214 / 396 | 132.312 / 192 | 73.845 / 6152 | 274.844 / 3724 |

AOT costs 76.7× and 10.0× the Zig/LLVM programs. Route AOT and tier 0
ranges overlap; no ordering claim between those two. Sensor already has lower
RSS than Zig. The missing optimization is not merely cheaper allocations.

Build identities at 1c8971e3 (post-merge host ReleaseFast, diagnostic v3,
standalone compiler, then both diagnostic native binaries):

```
0b82b227878efd27aed94d354a6dd090358400328ffdcbf7d1e9d0a14014ae8d  .zig-cache/whole-local/current/bin/mahina
e15926c9be5e802de443ee4667616a164607cb5e6b92f6a21ac6169d1c66601d  .zig-cache/whole-local/v3/bin/mahina
28ea9acdb7b650a0463627ab73111576e04e9ed6e7c1c155a77f4fa62b5db71f  .zig-cache/aot-compile
4f50b358776f30c31e8b1274c0d136f63451fb1cf5762cdd8c606074189576f5  .zig-cache/whole-local/d1/route_cost_matrix/native
bb80bb8b38db1704b284e60240bb05baf59acceee1b7342972965f8e8026c7e6  .zig-cache/whole-local/d1/smooth_sensor/native
```
