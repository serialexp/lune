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
