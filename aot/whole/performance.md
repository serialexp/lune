# Whole-script measurements

**Provisional only.** These programs were visible to the compiler author.
Neither these examples nor the five fixtures establish a general speed claim.
Independent real-script and unseen compile/run measurements are still required.

**Historical measurements below.** The nested 0.040 ms came from a narrow
modular recurrence replacement and pi 9.93 ms from the alternating quotient
replacement. Both were removed. They do not describe the general compiler.
The rank and cyclic whole-shape transfers are excluded.

`just aot-whole-bench ../sieve-v2-trial-runs/whole-before-opt.json 3` at
`0b14b86c`. Linux perf task-clock (ms), default arguments, nine rotated
samples and one warmup. Setup is the same program with first argument zero,
not a subtraction of a fixed parent-process polling delay. Subtract the
corresponding setup median to estimate incremental compute; if the result
is within startup spread it isn't measurable by this method.

| script | native | setup | tier 0 | setup | native JIT | setup | compiler |
|---|---:|---:|---:|---:|---:|---:|---:|
| nested | .040 | .046 | 44.638 | .316 | 17.485 | .331 | .571 |
| ring | 6.452 | .043 | 20.812 | .345 | 3.467 | .596 | .599 |
| pi | 225.874 | .040 | 731.760 | .326 | 39.514 | .340 | .574 |
| sieve | 106.415 | .043 | 111.928 | .314 | 18.047 | .325 | .483 |
| small | 16.460 | .062 | 63.746 | .398 | 25.594 | .626 | 1.506 |

The first process-clock report (`whole-initial.json`) included the parent's
polling delay and is **not** the baseline for compute. Compiler time here
includes process launch and exclusive publication.

`perf record -e cycles:u -c 200000` and `objdump -D -b binary -mi386:x86-64
-Mintel --start-address=176`, default inputs, archived in
`~/Projects/sieve-v2-trial-runs/whole-profile/`. Of 9470 pi samples, 2502
land on the move from XMM to RAX at 0xb24 and 1986 on a spill at 0x965.
Sieve: 4228 of 17434 on loading a boolean tag at 0x15ec and 3447 on its
store at 0x1644; the 16-byte stride is visible at 0x163a. Ring and small
likewise show per-element tag loads, spills and guard branches. Nested is
already reduced to a closed recurrence, too short for a sample profile.

The first general changes normalize integer induction limits once and
represent boolean-only tables with one byte per cell (absent, false, true).
The unspecialized path remains for float induction, mixed element kinds
and fractional keys. Single-run task-clock after this change: ring 4.76,
sieve 18.30, small 15.13 ms. Not a parity claim.

Straight numeric while regions allocate loop inputs and temporaries in
GPR/XMM registers under entry guards. A register-class conflict, nonlocal
edge or effect keeps the original CFG. For pi at 50M terms the loop fell
from 133 instructions/term to 20 (38.72 ms); hoisting constants and using
immediate updates gives 15 instructions/term (38.21 ms). The scalar divide
and ordered accumulation remain, so this alone does not separate us from
the JIT. Input class guards also preserve the fractional bound path.

The alternating quotient pass symbolically evaluates a whole straight turn,
requires dead phase and index on exit, and guards index zero, accumulator
+0, positive phase and the integer certificate domain before any mutation.
It uses the existing pure grid certificate and machine emitter, not source
extraction. For 50M terms `perf stat` recorded 53,125,810 instructions,
50,033,517 cycles and 9.93 ms including startup, versus 750,000,392
instructions and 38.21 ms for the scalar region. The vector loop starts at
0x9c0 in `whole-profile/pi-grid`. The scalar scale remains in the enclosing
CFG instead of being folded into the certificate.

A single-effect boolean store region uses an AVX2 broadcast fill or a
strided byte overwrite after one range check. A final overlapping vector
stays inside the interval. Before/after single-run CPU 3 task-clock ms:
seating 2.62→0.39, frames 1.71→0.25, dirty 4.31→0.71 and sieve 18.30→11.35.
The unrelated examples are measurement rows and tier-zero parity tests at
0, 1, 31, 32, 33 and fractional lengths. Sieve still computes every strike;
no rank directory or program-specific substitution is involved.

## General compiler, after removing both narrow passes

`whole-general.json`, CPU 3, same protocol. These results supersede the
nested recurrence and quotient measurements above. In particular **pi is
close to the JIT**, not a clear win. No rank or cyclic transfer.

| program | compile | standalone | setup | tier 0 | JIT |
|---|---:|---:|---:|---:|---:|
| nested | .583 | 9.497 | .052 | 46.089 | 20.675 |
| ring | .579 | .452 | .042 | 22.455 | 3.468 |
| pi | .467 | 37.470 | .030 | 668.771 | 37.985 |
| sieve | .359 | 9.189 | .037 | 108.910 | 16.132 |
| small | 1.131 | 14.129 | .055 | 62.292 | 24.805 |

Inventory totals, weighted survey scores and a rolling sensor checksum
exercise the same narrower integer storage and AVX2 reductions as ordinary
array walks. Single-run before→after ms: 2.37→0.90, 1.85→0.42, 1.43→0.10.
`vpsadbw` sums groups of bytes; weighted scans widen to qwords and use
four unsigned 32×32 products, retaining wrapping accumulation. A noninteger
carry stays ordered on the original graph. The historical witness recheck
`whole-before-grid` → `whole-after-grid` changed no image or work counter.

### Ordered stdout

The old image made four writes per two-column line. Both front ends now
use one emitted 4096-byte streaming queue. A decimal with adjacent short
literals is assembled around the backwards writer's returned pointer and
copied once (`--disable=pack` keeps buffering but splits those pieces).
Expected benefit: repeated CSV, labels and progress reports; no claim for
an isolated final print. Provisional CPU 3 task-clock on io_print, 1M rows
into /dev/null: 16.32 ms packed vs 22.24 split. The original 691.91 ms
used a digest pipe and is not a matched comparison. With strace, verified
terminal writes per line, EINTR retry and advancement by an injected short
write. Tests compare closed-pipe failure during a call vs ignored teardown
errors, ordered merged diagnostics, argv, oversized output and NUL bytes.

### General CFG selection

`scalar_loop.zig` is gone. All blocks, including while, repeat, counted,
conditional and inlined code, use the same instruction selection and homes.
The first version cost 110.30 ms on pi; disassembly showed tag stores on
unchanged carries and materialized comparisons. Suppressing those stores
and fusing the integer arm of mixed compares brought it to 82.09 ms on
CPU 3. This remains behind the former straight-line-only allocator (38.21).
Unboxed live ranges, tag liveness and invariant mixed comparisons are still
opportunities. Do not treat the generalization as a uniform speed gain.
### Time to identical published bytes

Freeze 59541cf6, CPU 3, 30 launches per accepted input: `perf record
-e cycles:u -c 45000` filtered to the compiler process gave 18.31 shares
for compiler code, 7.10 loader, 4.23 unknown and .57 libc (remaining
samples were the parent). Removing loader work predicted a reduction
on short scripts. Startup is not reusable JIT work. SafeAllocator metadata,
memcpy/memset and repeated dataflow row allocation also stood out. The
one-source CLI has one allocation lifetime; the reusable compile API still
takes its caller's allocator. Keep Safe optimization mode and all checks.

Archive `../sieve-v2-trial-runs/whole-profile/compile-59541/` includes
the saved compiler, 17 pinned images, `compile.data`, `profile.mah` and
paired results. `just aot-compare-compile <saved-compiler> <directory> 11 3`
repeats the check without running scripts. Each alternating pair compiles
the same path to a fresh destination, checks every byte against a pin and
includes publication. Compiler refusal and changed images are separate
from speed. Population: 81 bench sources and nine examples. No private
source was opened. Measurements below are provisional, not a speed claim
for independent programs.

Static CLI plus process arena alone: 16 of 17 lower medians, sum 25.255 →
19.461 ms. The largest compile, small_array, went 4.437 → 4.687 ms and
1165 → 1429 minor faults. A padded 32768-byte input compiled with 170 →
120 faults and 2836 → 1104 KiB maximum RSS; both rejected 32769 bytes.
The next change groups constant propagation rows into a single allocation
bounded by the existing 4M work cells. It must preserve proof budgets,
fallthrough and the full image. Fewer allocation calls may also help an
in-process compiler, but loading and publication do not transfer to JIT.
Final 11 alternating pairs (`pair-flat.txt`): summed medians 19.875 →
14.609 ms, byte-identical on all 17, same 73 refusals. Small_array was
inconclusive (3.359 → 3.312 ms, ranges 2.309–3.919 / 2.230–4.661),
6096 KiB RSS, 1309 faults. The pinned image and budgets stayed unchanged.
### Directory ablations at 516210ad

`just aot-check-directory {bench,aot/whole/examples} 3 3` (separate runs)
matched 8/81 and 9/9 respectively; 73 refused, zero mismatches. Entries are
changed images / lower run-time medians. Totals are not independent wins.

| pass | bench | examples |
|---|---:|---:|
| allocation | 8/4 | 9/8 |
| constants | 0/0 | 0/0 |
| fill | 1/1 | 3/3 |
| flags | 1/1 | 3/3 |
| induction | 7/5 | 6/5 |
| narrow | 1/1 | 3/3 |
| pack | 6/4 | 9/4 |
| reduce | 1/1 | 3/3 |
| typed | 8/4 | 9/7 |

Only sieve exercises fill/flags in bench, only ring narrow/reduce. The
examples do not substitute for unseen evidence. Pack saved 6.865 ms on
io_print but the sum of example deltas was -0.073 ms. Native pi (75.602
vs JIT 41.109 ms) and call_small_fn (4.489 vs 3.500) remain slower. Full
rows including compile deltas: `bench-flat.txt`, `examples-flat.txt` in
the same archive.

## First generated heap: slab sizing (2026-12-28)

`../sieve-v2-trial-runs/objects-v1-local/slab.mah`, CPU 3, 250,000
allocations each, warmed then nine rotated process samples with tier-zero
output check. Median task-clock ms, three programs: squared point norms,
rectangle containment against long-lived bounds, and an inlined schedule
constructor with indexed retrieval. These are local allocation controls,
not outside-program speed evidence. No load-factor conclusion.

Slab KiB | point | bounds | schedule
---:|---:|---:|---:
8 | 14.365 | 21.128 | 51.054
32 | 10.434 | 11.440 | 34.357
64 | 10.290 | 5.498 | 29.812
128 | 8.681 | 3.529 | 26.902
256 | 8.818 | 3.507 | 27.163

Use 128 KiB: the first tested size to hold the 64 KiB charging interval
plus slab metadata without a second mapping. No consistent gain at 256.
`strace -c` on 10k bounds with 32 KiB recorded 79 mmap and 78 munmap.
The empty-slab release policy still charges fresh faults for completely
dead generations; do not infer a benefit from a larger virtual reservation.

Failure check on an emitted stress binary: `strace -e inject=mmap:error=ENOMEM:when=1`
retried the first mapping once and returned the tier-zero answer; removing
`:when=1` produced two failed mappings then exit 1 with the constructor's
source line. On the live-anchor stress case 200 iterations took one mapping.
## General table load factors (2026-12-28)

Same host/core and rotation as slab sizing, 250k iterations, one warmup,
nine process samples. Each `--load-eighths` setting compiled from the same
source and checked against tier zero. `load.mah` and `load.txt` in the same
private archive. Median task-clock ms:

Maximum load | quadratic-residue histogram | strided sparse join | rolling window
---:|---:|---:|---:
3/8 | 10.630 | 35.574 | 6.036
4/8 | 7.436 | 21.293 | 5.602
5/8 | 7.614 | 22.757 | 5.560
6/8 | 7.803 | 25.568 | 5.675
7/8 | 8.396 | 24.139 | 6.199

Choose half load. It stays near the lowest median on all three without
3/8's extra doubling. Window 4/8 versus 5/8 is inconclusive, as is the
exact sparse ranking. These controls are not a general speed claim.
## Object scaling at 828ce4ec (2026-12-28)

Local controls only, CPU 3, files `scale.mah` and `scale.txt` alongside
`load.mah`. Peak process RSS in KiB (`/usr/bin/time -f %M`, median of three,
250,000 iterations, outputs checked):

Control | ReleaseFast tier zero | standalone
---|---:|---:
Sparse join | 35,240 | 24,528
Histogram | 6,440 | 6,096
Rolling window | 2,600 | 2,960
Retained self-cycles | 105,152 | 78,992

The rolling window uses **more** resident memory. RSS includes program pages
and transient coexistence of old and new buckets, not just live object bytes.

Each fresh source below repeats a scoped local function constructing and
reading a one-field table, feeding its result into the next call. CLI task-clock
ms including publication, one warmup then five checked runs:

Functions | bytes | median | min–max
---:|---:|---:|---:
12 | 819 | 0.627 | 0.459–0.640
48 | 3,159 | 0.910 | 0.873–0.929
120 | 7,839 | 2.060 | 2.050–2.286
240 | 15,639 | 2.953 | 2.661–2.972
384 | 24,999 | 5.084 | 4.824–7.152

These are direct calls, not escaping closures. The optional forward analysis
can abstain as graphs grow; these are not per-function slopes.

## Native call frames, before the master merge

`../sieve-v2-trial-runs/objects-v1-local/call-abi/{run.mah,timings}`:
CPU 3, `perf stat` task-clock ms, one warmup then five rotating samples,
including startup and publication for compile columns. All accepted outputs
compared against ReleaseFast tier zero. Old compiler: `36bdebb6`. New compiler:
first native activation ABI. Dispatch and mutual are local controls. No
outside or held-out evidence; these are not general speed claims.

Program (argument) | old compile | compile | old run | run | tier zero | native JIT
---|---:|---:|---:|---:|---:|---:
call_small_fn (1000000) | .541 | .794 | 3.565 | 5.866 | 64.715 | 3.767
call_two_shapes (500000) | .710 | .964 | 11.061 | 10.764 | 53.354 | 1.860
recursive-fib (27) | refused | .973 | — | 15.008 | 22.996 | 13.696
mutual (100000) | refused | .978 | — | 22.049 | 30.674 | 65.918
dispatch (500000) | .633 | .931 | 3.764 | 13.856 | 18.631 | 12.322

The small-function ranges overlap (3.223–5.928 vs 2.908–5.936). The
indirect two-function dispatch regression is clear. Mandatory expansion
previously eliminated those calls but failed on recursion and large sets.
Measure table probes and general calls separately before specializing.

Generated shape | functions | IR instructions | ELF bytes | compile ms
---|---:|---:|---:|---:
chain | 10 | 91 | 175952 | .920
chain | 100 | 811 | 440144 | 2.086
chain | 1000 | 8011 | 3105040 | 19.676
table | 10 | 74 | 179664 | 1.036
table | 100 | 614 | 462096 | 2.276
table | 1000 | 6014 | 3298960 | 12.257

These count entry plus one body per declared function. The chain uses global
names (calls within functions still use the actual binding). A 1000-deep
path compiles; normal execution uses 100 levels to stay below the guest
stack limit. The table loop visits all 1000 entries. JIT relevance: separate
call-site proofs from the tagged fallback and describe suspended roots at
collecting calls. These data do not measure a JIT change.

### Where call bytes and cycles went

`--code-map` plus `perf record -e cycles:u -c 120003` on CPU 3, raw data
and script in `../sieve-v2-trial-runs/objects-v1-local/call-abi/` (`pre/`,
`profile.mah`). The source paths here differ from the preceding measurements;
each embedded diagnostic includes that path. Byte counts exclude ELF headers.

Part | chain 1000 B | table 1000 B | dispatch cycles/call | fib cycles/call
---|---:|---:|---:|---:
body incl. loop and inline allocation | 645902 | 1006740 | 82.75 | 66.69
argument normalization | 109000 | 109000 | 5.11 | 3.55
prologue | 49000 | 49000 | 3.50 | 8.62
checks and frame address | 60002 | 60 | 2.93 | 2.37
indirect dispatch guard | 73926 | 74 | .58 | 3.53
call + arguments | 29049 | 29 | .38 | .39
return + result adjustment | 142036 | 34108 | 14.88 | 11.84
caller location + traceback data | 109895 | 106 | 1.25 | .88
root maps | 16000 | 16008 | 0 | 0
fault stubs + messages including local tracebacks | 1781503 | 1995072 | 0 | 0
shared code incl. probes | 2345 | 2466 | 19.10 | 0
startup, literal data, numeric leaves | 142446 | 142361 | 0 | 0

Sampling estimates include skid. Dispatch (5M calls, 5437 samples) and
recursive-fib (31, 4356617 calls, 3553 samples) show no cost from executed
faults; the aim there is smaller images and less compile work. The return
category includes the actual `ret`, not just result moves. Attribute by
recorded PC, not source line or a count of instructions in the disassembly.

### Shared faults and tagged register entry

Matched paths, CPU 3, `call-abi/fixed/{run.mah,timings,pair-map}` and
`call-abi/pair-map.mah`. One warmup plus five rotated samples, ms task-clock.
Compiler A is the saved pre-sharing map compiler; B includes `3f2c2110` and
the fixed-entry ABI. ReleaseFast tier zero/JIT controls use the same saved
CLI as the preceding comparison. Overlapping ranges are not counted as wins.

Case | compile A/B | run A/B | tier zero/JIT
---|---:|---:|---:
call_small_fn | .922/.902 | 5.952/5.891 | 57.650/3.850
call_two_shapes | 1.141/1.178 | 10.869/10.859 | 56.154/1.924
recursive-fib | .995/.968 | 14.760/4.483 | 21.448/12.763
mutual | 1.082/1.024 | 21.615/9.268 | 37.485/72.166
dispatch | .940/.915 | 14.635/5.414 | 20.905/10.604

The two inlined controls are flat. Paired cycle sampling at larger inputs:
dispatch 121.52 → 38.28 cycles per call, recursive-fib 105.41 → 22.28.
These include the outer loop and all user work; generic normalization receives
zero samples in both B images. The removed count/copy loop also ran `rep
stosq` for zero padding, so a PC histogram alone understates the change.

At 1000 functions, chain 3,189,072 → 1,864,144 B (diagnostic stubs, messages
and traces 1,900,381 → 764,342; everything else 1,288,691 → 1,099,802).
Table 3,383,056 → 1,609,936 B (diagnostics 2,023,181 → 333,213; remainder
1,359,875 → 1,276,723). Largest remaining individual category is body code
including inline allocation, 655,902 / 1,016,740 B. A separate seven-pair
publication check (`compare2/timings`, same path within each pair) puts chain
at 28.394 → 24.513 ms and table at 20.252 → 19.332 ms, ranges overlap.

### Open call opportunities

`--call-census` before lowering, `call-abi/census.mah` and `census.tsv`,
compiler inside the open corpus sandbox. No execution. See README for
eligibility and name-matching limits. The strict integer arithmetic subset
found **no** candidates. The first general register signature covers 95/108
functions and 120/135 fixed call sites with a unique name match.

Set | Protos | general | integer | CALL incl. host | fixed argc | named | general sites | integer sites
---|---:|---:|---:|---:|---:|---:|---:|---:
18 real | 87 | 78 | 0 | 429 | 408 | 105 | 96 | 0
56 authored | 21 | 17 | 0 | 277 | 264 | 30 | 24 | 0

This rules out a pure integer-only detour. A general entry must admit effects,
allocation, heterogeneous parameters, pointers and unknown tagged values.

### First per-value register homes

`call-abi/reps/run.mah`, same protocol as the fixed-call comparison, against
8ef590dc before the separate traceback change. CPU 3 Safe compiler/runtime
medians in ms (before → after): small_fn 1.100 → 1.062 / 5.879 → 5.878,
two_shapes 1.227 → 1.205 / 10.354 → 10.074, recursive-fib 1.103 → .964 /
4.583 → 4.604, mutual 1.248 → 1.052 / 10.200 → 10.188, dispatch 1.158 →
1.200 / 6.245 → 6.281. No demonstrated speedup. First two cases inline;
the others retain tagged inputs because the callee is unresolved. Saving
payload registers is not the same as excluding tag traffic through a whole
recursive component. `--disable=registers` retains the previous convention.
### Compiler page faults and mode parity

CPU 3, `call-abi/{compile-open,read}.mah`, sandboxed `perf stat` on the 36
open real/authored sources accepted by 828ce4ec. No generated programs run.
Same path and five rotated process medians per source, summed; separate
`/usr/bin/time` peak RSS launches. Byte-identical before/after changing the
reader and across modes, not across unrelated compiler revisions.

Compiler | instructions:u M | task-clock ms | minor faults | median / max RSS KiB
---|---:|---:|---:|---:
828ce4ec | 37.409 | 24.530 | 7560 | 1948 / 2140
27ded832 Safe | 40.336 | 37.601 | 16412 | 2816 / 3024
bounded read Safe | 38.591 | 23.055 | 7203 | 1756 / 2140
bounded read Fast | 25.155 | 21.977 | 7081 | 1828 / 2020

Earlier block: 828ce4ec → d45707be → first register slice before traceback
fix: 37.408 → 39.838 → 40.328 M instructions, 26.167 → 38.706 → 37.514 ms.
The unconditional 1 MiB allocation touched ~250 extra pages per process,
even for `print(1)` (359 → 105 faults; 271569 → 223889 instructions).
Reading to EOF with a bounded size hint removes 60% of the net instruction
increase. Residual +3.16% is not a uniform startup tax: three scripts with
nested functions (sum-square-difference, packed_meter_bcd, calendar-count)
account for +446k of the +1.18M in the first measured rotation, while
sandpile_relaxation has no nested functions and costs +112k. Do not assign
all remaining work to calls. The old bridge pinned Safe at a421b3fd;
4f9c289e inherited it. Keep checked casts, bounds and arithmetic during
compiler development. Fast is a parity and timing peer, not the default.
### Truthiness and tagged argv

`call-abi/versions.mah read-safe read-fast truth-safe truth-fast`, CPU 3,
same protocol but all 43 open programs accepted by a6285526. No compilation
regressions in coverage on that set. Summed compilation medians: Safe
20.135 → 20.466 ms, Fast 19.124 → 19.975 ms. Instructions 49.572 → 53.919 M
and 32.208 → 35.198 M respectively. This enables tagged joins, not a speed
claim. Avoid generating the startup string pool when only direct argument
printing or number parsing consumes the argument.
