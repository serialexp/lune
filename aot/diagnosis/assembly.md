# Six whole programs: x86-64 diagnostic references

No compiler changes, trial invitations or trial evidence. These are hand-written
assembly, **not** LLVM output. The two older Zig/LLVM builds are separate
comparators. No Zig results for the other four. The references answer what a
specialized program can do on the published inputs, not what arbitrary Mahina
source is entitled to assume. See [measurement method](README.md).

## Default inputs: process CPU ms / peak KiB, medians

| program | assembly | AOT | JIT | tier 0 | Zig/LLVM | assembly bytes / calls | AOT bytes / calls |
|---|---:|---:|---:|---:|---:|---:|---:|
| route_cost_matrix | 0.816 / 192 | 265.506 / 6092 | 31.629 / 6532 | 250.427 / 4300 | 3.616 / 648 | 912 / 3 | 157192 / 34 |
| smooth_sensor | 0.405 / 192 | 76.034 / 192 | 45.262 / 5960 | 188.285 / 3724 | 9.280 / 396 | 1384 / 2 | 160320 / 11 |
| delivery_merge_sort | 13.7075 / 4800 | 1312.245 / 147342 | 194.9255 / 11716 | 184.3695 / 9868 | — | 896 / 3 | 163520 / 145 |
| reporting_tree_rollup | 4.4295 / 192 | 113.9865 / 192 | 69.452 / 6344 | 181.409 / 3724 | — | 824 / 2 | 157960 / 56 |
| bounded_counter | 3.3475 / 192 | 82.8245 / 192 | 125.409 / 6020 | 196.039 / 3468 | — | 792 / 2 | 161152 / 7 |
| normalize_labels | 1.4485 / 192 | refused get_field:7 | 234.453 / 4744 | 217.7415 / 3724 | — | 872 / 2 | — |

[Split](split.tsv) uses seven rotated orders; [four](four.tsv) uses four
(including labels, three engines). Each other public input checked once.
[Effects](effects.tsv): engine `program` = AOT, `native` = Zig/LLVM, stripped
assembly vs actual files as built, bytes and `strace -c` completed calls in a
separate default run including execve, excluding nonreturning exit. Thus assembly
has one write and zero or one mmap after exec. RSS is wait4, not allocated bytes.

## What explains the gap?

| fixture | AOT | plain dense scalar | tuned scalar | vector | sequential shares |
|---|---:|---:|---:|---:|---:|
| route | 265.506 | 8.833 | 5.673 | 0.816 | 97% / 1% / 2% |
| sensor | 76.034 | 8.230 | 1.927 | 0.405 | 90% / 8% / 2% |

Each share is the adjacent reduction divided by AOT minus vector. **Not an
isolated attribution**: plain preserves source loop order and conditional updates
but already uses registers, narrow arithmetic, direct memory, no tagged frame or
runtime. The first share includes those code quality changes; it is an upper
estimate for representation. Then route skips unreachable rows and uses cmov;
sensor replaces divides, folds symmetric taps and carries history in registers.
The last step vectorizes those scalar loops, including phase and tail handling.
The register/code quality component cannot be assigned exactly from these runs.
The dynamic counts below explain why representation is first. Vectorization
still matters: 6.95× and 4.76× against tuned scalar. Disassembly of the two
Zig/LLVM hot loops shows scalar unrolled cmov and scalar sample arithmetic,
respectively, not packed relaxations or samples. No LLVM comparisons elsewhere.

## Additional exclusive instruction counts

Same conventions as [first two](README.md). Body compare counts are audited
patterns, **lower bounds** outside those patterns; no call-dispatch, library or
GC counts included. `mmap` includes frame startup. Allocation count is tag-6
publication (including capture cells and descriptors). The five compiled cases
need no indirect calls, object headers, boxed element/cell reads or hash probes
once input class and range are guarded. At least the repeated body compares can
be discharged on that path; input checks cannot. No claim of a complete count
of every tag comparison in the executable.

| input | AOT Ir | VM with JIT Ir | anonymous Ir | body tag cmp | probes | boxed reads | frame tag loads | objects / mmap | indirect |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| merge 1024 | 5556419 | 13609396 | 1685893 | 589121 | 67088 | 40436 | 314789 | 4 / 37 | 0 |
| rollup 4096 | 4858174 | 14180652 | 2317855 | 413559 | 77129 | 66871 | 159404 | 3 / 28 | 0 |
| counter 8192 | 3919923 | 10984104 | 2051425 | 393223 | 0 | 65536 cell | 172061 | 11 / 3 | 8192 |
| labels 128 | refused | 1737751 | 0 | — | — | — | — | — | — |

Labels tier 0: 1680490 Ir, no anonymous instructions in JIT mode at this size.
Counter cell reads are `mov r8,QWORD PTR [rcx+0x68]`, not table reads. Merge
uses **four long-lived arrays**, not repeated short-lived tables. Rollup uses
parallel columns, not actual record syntax. Counter exercises closures; labels
exercises method lookup. Do not extrapolate this to dynamic metatables.

## Proofs behind the sequences

All six retain input selection, decimal integer parsing with fractional floor,
zero, actual loop counts, stdout decimal conversion with tabs/newline and short
write retry. See [process.inc](asm/process.inc). Scope is missing or public
finite nonnegative decimal arguments, **not** a replacement for `tonumber`:
other syntax, floating-point rounding at integral boundaries, resource failures
and out-of-range arguments are not equivalent. Each MAX_N guard precedes the
kernel. No source integer can overflow for these bounds; outside them a compiler
must retain full numeric/error behavior. No observed timing licenses a guard.

- **Route:** initialized dense rows, nonnegative costs, zero diagonal, candidates
  ≤2,000,000. Padded columns never select a row or enter the sum. The pivot row
  cannot change, so 16 independent u32 relaxations use AVX-512 add/min. A cost
  of one million cannot improve any cell. Sum ≤4096²×7,000,000 fits i64.
- **Sensor:** seven initialized cells and symmetric weights permit shifts across
  two consecutive 16-lane sample blocks. Advance modular residues by 16 steps;
  mask the last block. Samples 0..248 imply sum −992..6200. Bias by 2100;
  `49933*21 = 2^20+17`, so the reciprocal error for 0..8300 is below 1/21;
  subtracting 100 restores floor, not truncation. Widen squared deltas before
  accumulation, bounded by 1e9×600². Scalar controls keep the same rounding.
- **Merge:** each pass produces every destination once; next pass swaps distinct
  buffers. Bounds clip both runs and exhausted tails copy only the remainder.
  Key ≤702 and unique original index ≤16M fit one ordered pair in 64 bits;
  sorting pairs preserves ties. Nonnegative checksum before final reduction
  ≤742×(16M)², so postponing modulus is exact. Scalar.
- **Rollup:** 1..1023 initialized, parent halves until root. Eligibility folds
  into thresholds 0 for never and 36199 for root because cents are 1200..36199.
  Independent read-only and mutable columns; digest ≤1e8×36199×1023. Scalar.
- **Counter:** two distinct factory results, four captures each, no observer of
  identity; inline the known charge operations. Balance ≤81; rejection ≤48n,
  weighted ≤486n. Both totals stay live even across the other call. Scalar.
- **Labels:** five immutable ASCII strings and known pure methods permit constant
  evaluation of case, separator collapse and trimming. Every result is nonempty;
  byte indexing equals codepoint indexing here only. Keep runtime selection and
  index, hash recurrence (<98M before modulus), length total ≤13n. Scalar.

## Phase 2 prerequisite: retained keyed records and short-lived table churn

Diagnostic references only — **not** trial evidence, no compiler or ledger
changes, and neither reference admits code (Rule Z-0). Measured on CPU 3 over
five rotated orders inside Bubblewrap (`../aot-open-corpus/capability/host.lua`,
1 GiB address-space cap, `wait4` user+system CPU median and peak RSS max) using
the sealed Phase 1 Safe compiler (`bc671477…`) and `ReleaseFast` host VM
(`96bb7f46…`, `40,640,584` bytes). Raw samples: [phase2-prereq.tsv](phase2-prereq.tsv);
image sizes and `strace -c` calls: [phase2-effects.tsv](phase2-effects.tsv).

### Published memory sizes: CPU ms (median) / peak RSS KiB (max)

| workload (size) | assembly | stack control | AOT (Phase 1) | JIT | tier 0 |
|---|---:|---:|---:|---:|---:|
| `retained_records` small (1,024) | 0.060 / 192 | — | 1.407 / 4,416 | 0.579 / 6,212 | 0.402 / 4,108 |
| `retained_records` medium (32,768) | 0.193 / 768 | — | 56.438 / 141,212 | 5.107 / 19,844 | 6.370 / 17,932 |
| `retained_records` large (262,144) | 1.512 / 6,144 | — | OOM (`481.7 ms / 1,048,148`) | 62.653 / 118,340 | 69.621 / 116,428 |
| `repro-retained-records` (250,000) | — | — | OOM (`496.3 ms / 1,048,152`) | 46.884 / 108,356 | 51.200 / 106,444 |
| `churn` small (4,096) | 0.054 / 192 | 0.053 / 192 | 0.069 / 192 | 0.848 / 5,704 | 0.681 / 3,916 |
| `churn` medium (65,536) | 0.092 / 192 | 0.093 / 192 | 0.339 / 192 | 6.374 / 5,704 | 6.611 / 3,916 |
| `churn` large (524,288) | 0.363 / 192 | 0.378 / 192 | 2.300 / 192 | 48.482 / 5,704 | 51.486 / 3,916 |

### Bytes per live record, executable size, and syscalls at `large`

| workload / engine | gross B/record | marginal B/record | exe bytes | total syscalls | `mmap` / `munmap` | status |
|---|---:|---:|---:|---:|---:|---|
| `retained_records` `asm` (262,144) | 24.0 | 24.0 (`L-M`) | 736 | 3 | 1 / 0 | ok |
| `retained_records` `tier0` (262,144) | 454.8 | 439.7 (`L-M`) | 40,640,584 | 3,247 | 1,611 / 1,611 | ok |
| `retained_records` `jit` (262,144) | 462.3 | 439.7 (`L-M`) | 40,640,584 | 3,326 | 1,647 / 1,646 | ok |
| `retained_records` `aot` (32,768 / 262,144) | 4,412.9 (`M`) | 4,412.8 (`M-S`) | 152,768 | 243,253 (`L`) | 243,232 / 16 (`L`) | OOM at `large` |
| `churn` `asm` (524,288) | — (192 KiB) | 0 | 648 | 2 | 0 / 0 | ok |
| `churn` `churn_stack` (524,288) | — (192 KiB) | 0 | 672 | 2 | 0 / 0 | ok |
| `churn` `aot` (524,288) | — (192 KiB) | 0 | 10,544 | 3 | 0 / 0 | ok |
| `churn` `jit` (524,288) | — (5,704 KiB) | 0 | 40,640,584 | 227 | 101 / 101 | ok |
| `churn` `tier0` (524,288) | — (3,916 KiB) | 0 | 40,640,584 | 167 | 74 / 74 | ok |

`retained_records` AOT fails with `mahina: runtime error: out of memory at
program.lua:4` at `n = 250000` and `n = 262144` (and `repro-retained-records.lua`
fails at `program.lua:3`) after hitting the 1 GiB sandbox address-space limit.
At `small = 1024`, `retained_records` AOT already issues `1,048` syscalls
(`1,036 mmap`, `8 munmap`) — roughly one 4 KiB mapping per record.

### Proofs and honest boundaries for the two new references

Both references keep `process.inc` (`DEFAULT_N = 0`, `MAX_N = 16777216`,
fractional floor, stdout decimal formatting, short-write retry) and pass 100%
differential checks against tier-0 across missing arg, `0`, `1`, `10.5`,
wrap boundaries (`16/17/18` and `30/31/32`), `small`, `medium`, `large`, and
`250000` (31 assembly checks total). Neither collapses loops to closed-form
polynomials or fuses passes.

- **`retained_records` ([retained_records.s](asm/retained_records.s)):**
  Honest two-loop contiguous unboxed array-of-structs
  (`{i64 sequence, i64 weight, i64 balance}` = 24 bytes/record, no table
  headers, no hash buckets, no value tags). For `n > 0`, allocates `24 * n`
  bytes with one anonymous `mmap` (reclaimed at exit, matching
  `delivery_merge_sort.s`), Loop 1 writes every field of all `n` records to
  memory using a branchless cyclic counter (`0..16`) equivalent to `i % 17` for
  `i = 1..n`, and Loop 2 reads all three fields back from memory to accumulate
  `sum`. At `MAX_N = 2^24`, `sum < 4.7e15 < 2^53 < 2^63` and `24 * n = 384 MiB`.
- **`churn` ([churn.s](asm/churn.s) and [churn_stack.s](asm/churn_stack.s)):**
  Honest `1..n` loop computing `i + (i % 31) * (i + 5)` with a branchless
  cyclic counter (`0..30`). `churn.s` inlines `contribution(i)` and scalar-replaces
  the non-escaping record in registers; `churn_stack.s` constructs the 24-byte
  `{first, second, third}` struct on the stack (`[rsp+0/8/16]`) every iteration
  and reads the fields back from memory. At `MAX_N = 2^24`, `sum < 4.4e15 < 2^63`.

### What this implies for Phase 2 trials

1. **Retained keyed records are a 184× memory cliff in current AOT and an 18×
   memory / 41× CPU gap vs JIT.** Current AOT compiles `retained_records` via
   untrialed legacy table leaves (`152,768` bytes) that issue one `mmap` per
   escaping table (`4,413 B/record`), crashing with OOM before `large = 262,144`.
   Even the VM/JIT uses `440 B/record` marginal (`118 MiB`, `3,326` syscalls,
   `62.7 ms`). A closed-shape unboxed AoS representation cuts retained records
   to **24 B/record** (`6,144 KiB` exact, `1 mmap`, `1.51 ms` — **41.4× faster**
   and **19.3× less peak RSS** than JIT) without loop fusion. Phase 2 therefore
   needs **shape + alias + container-element specialization** (packing homogeneous
   escaping records into flat unboxed storage) alongside a **packed slab/arena
   generic-table fallback** so even dynamic/escaping tables never pay one `mmap`
   per object.
2. **Escape analysis eliminates heap churn, but tagged frames and helper calls
   still cost 6.3×.** On `churn`, legacy untrialed AOT already inlines
   `contribution(i)` and keeps the non-escaping 3-field record on the stack
   (`10,544` bytes, `0 mmap`, `192 KiB`, `2.30 ms` — `21.1×` faster than JIT).
   Yet `churn_stack.s` (`0.378 ms`) is within **4.1%** of pure register scalar
   replacement (`churn.s`, `0.363 ms`), proving that **stack-vs-register
   materialization is a tiny second-order difference once fields are unboxed**,
   whereas Phase 1's remaining **6.3×** gap (`2.300 ms` vs `0.363 ms`) comes
   from 16-byte tagged frame slot traffic and calling an out-of-line `% 31`
   helper inside the loop. Phase 2's escape/lifetime + unboxed scalar/record
   lowering should prioritize **unboxed field representation and inline
   arithmetic** (whether register-promoted or unboxed on stack) over chasing
   fragile stack-store elimination alone.

## Repeat

Use the first two build commands and V/C/D convention in [README](README.md).
Before assembly, generate the other four directories with `V aot/diagnosis/profile.mah
D C delivery_merge_sort 1024 reporting_tree_rollup 4096 bounded_counter 8192
normalize_labels 128`. For labels pass `refused` after D/F to count.mah. Then
pass all six names as separate arguments after `V aot/diagnosis/assemble.mah D`;
`V aot/diagnosis/{check,measure,effects}.mah D V` each take those same names.
Use an AVX-512F host. check.mah compares 224 runs including all scalar variants
against tier 0. Exact sample order: split first two, four others (labels used four
rotations in the recorded run). Profile and count before interpreting audit.mah.
To repeat the Phase 2 prerequisite measurements, run `V aot/diagnosis/phase2.mah
D V C 5` with `D` on the project disk (never `/tmp`), `V` a saved host
`ReleaseFast` VM, and `C` the Safe `aot-compile` binary.
