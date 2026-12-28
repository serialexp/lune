# Tagged arithmetic — Gate 4 bounds, not admission

## Necessary work and finite search

Linux SysV AMD64 v3; packet rounding, masked exceptions, gradual underflow.
Each call must return bits *and* kind/status. Changing only a kind changes
`1+1` from integer addition to promotion or a type error. Changing only the
sign of a nonzero divisor can require both a different quotient and remainder.
A binary implementation must distinguish both operands, while NEG and FLOOR
must ignore the right. A required nonnumber outranks integer zero. A correct
process must preserve prior prints before any failing operation and distinguish
status, diagnostic bytes and location. No positive minimum for scratch memory, tables,
additional stack, imports or system calls: synthesis uses none.

`zig test aot/bounds/int-arith-v1/search.zig -O ReleaseSafe`:

1. **Opcode dispatch.** One ordered binary threshold test per internal node,
   eight distinct leaves, no tables or computed branches. Count conditional
   branches, not CMPs or cycles. Splitting a contiguous interval at every
   internal boundary and taking each pair of subtrees once enumerates all
   429 trees. Minimum worst depth **3**, minimum sum **24**, same unique
   balanced witness (splits 4, then 2/6, then 1/3/5/7). The synthesis shares
   flags and uses asymmetric paths: ADD/SUB/MUL/NEG 4/3/4/2, DIV/IDIV/MOD/FLOOR
   4/4/3/2 conditional jumps. An indirect table is outside this grammar.
2. **Tag and integer paths.** Exhaust all nine pairs for AND/OR classification.
   Wrapping increment is bijective, so `(u64(y)+1) <= 1` selects precisely −1
   and zero (also exhaustively checked at 16 bits). Never issue IDIV on these
   cases. For d=2^k, q=x SAR k and r=x AND (d−1) give x=q·d+r, 0≤r<d.
   For divisor −d use −q−[r≠0] and r−d if nonzero, else 0 remainder. Compare
   against widened signed floor around both extrema, zero and ±d through
   k=63, including the wrapping quotient and unsigned magnitude of INT64_MIN.
3. **Remainder schedule.** Enumerate widths 2..53 and exponents 0..2045 for
   the synthesis odd-divisor path, normalized gap >372. Check initial exponent,
   shift headroom and exact recurrence through **3–6** squarings. Intermediate
   gaps take at most six 62-bit reciprocal steps. For d in [2^52,2^53) and
   r<2d, downward reciprocal error ≤1 at scale 2^116 causes quotient error
   <1 before truncation, so residue stays <2d. One subtraction suffices.
   This verifies bounds, not every possible mantissa or all competing routines.

Resource floor: with one binary decision per resolved level and no speculation,
eight outcomes need three levels. The table instead needs address → signed
offset load → target addition → indirect jump. For a dependent multiply stream
of n integer operations, without cross-call fusion the arithmetic dependency
alone has n multiply results in series. For floating FLOOR_DIV the scalar
recipe depends on division then downward rounding. No latency, prediction,
cache or global optimality claim follows from these models.

## Controlled swaps

After 3193eb5f use `./zig-out/bin/mahina aot/bounds/int-arith-v1/swap.mah
MODE FRESH/entry.S` per mode. The generator checks the immutable synthesis
source digest. `witness` realizes the balanced minimum; `table` substitutes
an eight-entry read-only relative jump table. `power` keeps dispatch, but
guards both integer quotient and remainder for signed powers, including
INT64_MIN. Other inputs keep guarded IDIV. All bodies rechecked with the
unchanged sandbox, CPU 3, same seed and sampling as first.md. No provider
or operator source modified. Layout moves with the edits: unrelated shifts
in unchanged paths cannot be credited to arithmetic.
Private ../int-arith-v1-trial-runs/: five rotated callable scores in the
mode directories. The tail of the initial process block overlapped a paired
run on CPU 3. Retained those diagnostics privately; replaced **all three**
process blocks and all nine paired comparisons as a set, serially with
reversed mode and comparison order, under serial/. No selection of best runs.
All 82 regions matched for every control in both process blocks, zero warm
or cold JIT median losses. Report serial/ only. 16 alternating AB/BA pairs,
both order medians must agree or split, SMT sibling medians zero. Full data
in `MODE-regions.tsv` and `MODE-vs-BASE.tsv`; serial/paircheck.mah verifies
the paired metadata, listings and every per-region median from raw samples.

| Mode | text / other / mixed ELF B | mixed ns | mixed warm/cold µs | huge-mod ns | vs synthesis | vs Neon R1 | vs Claude R1 |
|---|---:|---:|---:|---:|---:|---:|---:|
| witness |1982/0/17936|721|61/80|3677|13/35/34|38/18/26|41/16/25|
| table |1950/32/17936|692|67/97|3707|15/52/15|22/21/39|36/19/27|
| power |2055/0/18016|711|63/85|3657|31/16/35|47/12/23|55/14/13|

All peaks 196608 B and 3–4 syscalls. The balanced witness is 49 ns slower
on count=256 (16/16), despite its minimal worst depth. The table takes 50 ns
more there and 100 ns more on large-mod, but saves 9 ns paired on mixed
versus synthesis and 10 ns versus Neon R1. Claude R1 still wins huge-mod:
the three variants lose 280.5, 331 and 290.5 ns respectively. The guarded
power path costs 89 B text, wins at shifts 6 and 13 (20 ns each), loses at
the other eight including 62 (+30 ns), and loses on power-idiv (+20 ns) and
large-mod (+50 ns). Do not treat a runtime check as a free strength reduction.
No single fastest implementation and no measured gap to a global cycle floor.

## Proposed general rule — not implemented

For an immutable numeric operation, prove the opcode, operand tags, bounds
and effect order separately. A known opcode needs no generic dispatcher;
where dynamic, prefer the synthesis direct split over the uniformly balanced
or table alternative by default. Keep exact tag and bits throughout. For
unknown numeric kinds test the tag intersection, then distinguish mixed from
nonnumeric before conversion. Guard signed IDIV against zero and −1, then
correct a nonzero opposite-sign remainder and quotient. Do not add a dynamic
power guard. A statically proved divisor could avoid the test; its source
performance has not been measured. Preserve binary64 operand order, integer
promotion, signed zero, separate rounding, FLOOR's −2^63 ambiguity and exact
MOD fallback including subnormals. Prefer the synthesis's bounded magnitude
reduction over repeated FPREM for large gaps (huge-mod −58624.5 ns paired
versus operator), accounting for its larger footprint. No caller FMA fusion.

A failed conversion may yield nil: preserve the correct type or bad-argument
diagnostic, prior stdout, source location and terminating status. Reject
unproved globals, semantics or side effects before publication. Apply only
through independent source trials; no benchmark pattern, code blob, new
compiler support, live JIT change or Gate 5/6 claim here.
