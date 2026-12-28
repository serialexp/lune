# CLI startup v1 — Gate 4, not an admission

Gate 1 `cadaa388`, freeze `a62670a7`, independent `3600fb40`, private
revisions `4e91d831`, separate synthesis `c17e3ab9`. Seven attempts used;
Neon first rejected without running (a page-safe load still reads past NUL).
See first.md, revision.md, synthesis.md for review, models, measurements and
order reversals. No compiler edits. No assumption that argv is used by source.

## General lower bounds

Linux SysV x86-64-v3; immutable arguments, pointer array of exactly argc
accessible slots, no string length or padding guarantee. With argc <= 1 no
argv dereference is legal in general. On independently stored valid arguments
an implementation must distinguish each pointer from a pointer to an invalid
string, every payload byte from FF and every terminator from an invalid
extension. For m such arguments with N payload bytes, worst-case valid input
therefore requires inspection of m pointers and N+m bytes (not necessarily
that many instructions). Alias reuse is not ruled out. On a previously unseen
string a first touch advancing past the known nonzero prefix cannot include
another byte after the first unknown byte: it might be NUL. This concerns
architectural reads, not branch speculation. Wide rereads within an already
proved span are legal. Stop before accessing any later string on failure.

No valid-path sink calls. For invalid input the 56-byte diagnostic requires at
least one callback, exactly 56 accepted bytes for status 1 and no further call
after zero or fatal error (status 2). Each suffix depends on the previous
result. Up to 56 positive writes, no finite bound on EINTR retries. Process
entry adds exit, so one syscall valid and at least two invalid. strace totals
here include execve and omit nonreturning exit. These are effect bounds, not
cycle predictions or a minimum ELF size.

## Checked finite bounds

`zig test aot/bounds/cli-startup-v1/search.zig -O ReleaseSafe`:

1. Strict validation of one NUL-free string as a complete deterministic
   byte automaton needs **nine states**, including dead. The transition
   witness uses ready, generic 1/2/3 continuations remaining, constrained
   E0/ED/F0/F4 and dead. Only ready accepts at end. All states are reachable
   after one byte. Starting with different acceptance at end, three rounds
   of suffix extension over all 255 symbols separate every distinct pair.
   A shared state would give the same verdict on a distinguishing suffix.
   Independent scalar arithmetic checks every 2/3/4-byte payload including
   overlong encodings, surrogates and out-of-range values. Misplaced leads,
   truncation and absorbing failure checked separately. This does not require
   a nine-row table: the operator assembly encodes pending states in branches
   and registers, with failure as immediate exit.
2. Scalar ASCII scan grammar: choose width n=1..16, n−1 signed memory
   cmp/jle pairs, one pointer advance, last cmp/jg backedge. Early exits
   use flag-preserving lea/jmp; reload only the high byte. At each position
   enumerate all 256 byte values and verify stop and recovery offset. For a
   complete nonzero ASCII block count retired instructions, ignoring entry,
   exits and alignment. All 16 widths enumerated; `(2n+1)/n` has unique
   minimum **33/16 instructions per byte** at 16. Width cap is a search
   choice, not an ISA limit. The witness disassembly at 46..a7 hex has 16
   byte loads and 16 conditional branches plus one add. If load and branch
   capacities are L and B per cycle, this grammar needs at least
   max(16/L,16/B) cycles per block, plus the loop-carried address constraint
   (a further lower bound, not additive). Fusion, prediction and contention
   are not priced. Wider scans, predicated addresses and vector validation
   are outside the grammar. No x86-wide optimum claimed.

## Controlled scans

`./zig-out/bin/mahina aot/bounds/cli-startup-v1/swap.mah N DIR/entry.S`
with separate fresh directories, N=1 (compact) or 16 (witness). Only the
ASCII scan in pinned entry.S changes. Reproduced source SHA-256:

- 1: `60c43374ec14d540c5dc32ba52fd1590530b7c5586448179200f4258c107d9ca`
- 16: `41a2f5713a684b0e41fc88a7129f9606e7e5f970208f5c109edc42eaf621e56f`

Private `../cli-startup-v1-trial-runs/`: score.mah (just trial-score,
operator control), native.mah, summarize.mah, paired.mah (just trial-pair),
compact/local.VK0MF8tc and witness/local.3042RA05. Same CPU 3 and frozen
seed, five rotating callable processes, stable objects, isolated native
replay, 64/64 output and status matches and no warm/cold JIT median losses.
See `*-regions.tsv` for each region, spreads, peak RSS, image and syscalls.
Both holdouts 196608 B peak and 1/2 traced calls. 56 B separate rodata.

| Width | text / ELF B | no args / ASCII 32768 / valid / invalid ns | valid warm/cold µs | invalid warm/cold µs |
|---|---:|---:|---:|---:|
| 1 |280 / 968|130 / 7995 / 4438 / 3677|95 / 126|82 / 149|
| 16 |463 / 1152|140 / 6241 / 4538 / 3336|116 / 141|108 / 148|

16 alternating pairs per comparison, both order medians agree or split.
Sibling busy medians 0.45–1.0. Width 1 vs own 16/4/44 faster/slower/split,
ASCII and both holdouts split. Width 16 vs 1 **19/38/7**: 32 KiB ASCII
−3511.5 ns, both holdouts split. Width 16 vs own 20/20/24: ASCII −2815 ns
but holdouts +325.5/+280.5 ns. Unrolling helped long ASCII at a cost of
183 additional text bytes vs width 1; it did not help the domain generally.

Width 16 vs Claude R2 **0/57/7**, Codex R2 1/29/34, Neon R2 20/15/29,
synthesis 7/26/31. Claude R2 beat the witness on all 16 pairs each at
ASCII 32768 and both holdouts (+1998.5/+2439.5/+1904 ns witness deltas).
It also beat synthesis in 50 regions, but costs 4616 B ELF vs Codex R2
1160 B and own 960 B. No controlled attribution of that difference to one
instruction. No universal process winner or known gap to optimal cycles.

## Transfer questions, not a compiler choice

A no-argument fast return must depend on runtime argc, never liveness of
argv in source. Validate before any visible user effect, resetting state at
each NUL. Splitting a scalar across arguments is invalid. A readable page
is not proof of a span. Retain exactly the unconsumed diagnostic suffix,
retry EINTR, and leave without running user code on either error status.
Measure shared prelude size, cold faults and call costs on unrelated sources
before choosing any implementation. Gate 5 and compile-time work not started.
