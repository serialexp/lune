# CLI print v2 — Gate 4, not a compiler admission

Freeze `e5d53281`, first `001218a7`, revisions `4bf146cd`, synthesis
`0281061c`. Seven paid attempts consumed. All six blind submissions and the
separate synthesis passed sampled correctness. See first.md, revision.md and
synthesis.md for audits, sizes, process comparisons and paired reversals.
No v1 participant or v1 timing is counted. No source transfer yet.

## Unavoidable effects and machine-checked bounds

Linux SysV x86-64-v3, single-threaded, standard packet FP controls. Count
actual output bytes, not the mathematical magnitude or string codepoints.
Arbitrary raw spans force delivery of every byte, not necessarily a user-space
copy. Distinct outputs require distinguishing their input (e.g. signed zeros,
NaN signs, the last byte of a span, and an empty argument versus no argument).
With an unrestricted sink, successful execution requires a write for each
nonempty descriptor and each nonempty forced flush interval on that descriptor.
A line-mode end print contributes LF even on an empty line. A diagnostic forces
stdout before stderr. On short writes each new suffix depends on the previous
result; repeated EINTR means there is no finite worst-case call count. Zero or
fatal failure forbids any later callback. Process entry adds TCGETS and exit;
these counts exclude execve and launcher work. No positive general bound on
static digit-table bytes: arithmetic or dynamic construction can replace them.

`zig test aot/bounds/cli-print-v2/search.zig -O ReleaseSafe` checks three claims:

1. **One immutable span plus LF, full mode.** Grammar: 4096-byte staging,
   release zero or more full buffered prefix blocks, optionally direct-write
   the remaining long span, buffer the final suffix and distinct LF. No
   writev, source mutation or extra scratch. For n=q·4096+r, prefix choice
   b=0..q costs b + [b<q] + 1 writes. Splitting a direct suffix cannot improve
   this: replace its nonempty direct chunks by their union, leaving any short
   remainder to LF. A buffered-only path costs q+1. Each q has identical
   choices for all legal r. Enumerated all q,b through 1 MiB and checked each
   length. Minimum one below 4096, two otherwise: source and LF cannot occupy
   one permitted contiguous buffer then. With entry overhead, 3 or 4 syscalls.
   At 32768 bytes the synthesis attains four; buffering alone takes eleven.
   This is **not** a lower bound of ceil(n/4096) on arbitrary direct writes.
2. **Power payload.** For K=−292..324 use floor division by w, one normalized
   192-bit coarse anchor per quotient, w exact normalized 64-bit remainders
   and a single-limb step 5^w. Exclude padding, code, other tables and unwind.
   The single-limb step restricts w to 1..27. Enumerating those widths gives
   minimum 24·24 + 27·8 = **792 B** at w=27 versus 617·16 = **9872 B** for
   a dense direct map. This is a layout minimum, not a minimum for every
   possible power generator or a proof that every width rounds correctly.
3. **Witness.** For the winning width independently reconstruct each upward
   rounded anchor using 256-bit arithmetic. Check the multiply/shift quotient
   for every index, combine and normalize, and compare all 617 factors with
   exact 1024-bit integer floor-plus-one. This checks the table mathematics,
   not every downstream binary64 rounding case. Factoring costs two dependent
   table inputs to a three-limb product with carry propagation versus one
   direct 16-byte entry. No universal cycle floor follows from that dependency.

## Materialized controlled swaps

Use `./zig-out/bin/mahina aot/bounds/cli-print-v2/swap.mah compact DIR/entry.c`
or `buffer` with separate fresh directories. The generator checks sealed C
hashes. Rejudge as operator controls through the v2 sandbox. CPU 3, same seed,
five callable processes in rotation and full native process replay, no tier-zero
mismatches or warm/cold JIT losses. Tables include all 73 regions; pair files
are 16 alternating pairs, new minus old, with order medians and sibling busy
fractions. Comparisons are local to their blocks; high sibling activity and
order disagreements rule out assigning a single absolute speed to an entry.

| Mixed stream | code B | rodata B | ELF B | warm/cold µs | ns/stream |
|---|---:|---:|---:|---:|---:|
| Synthesis |5203|10384|24656|136/244|3566|
| Compact |5267|1304|15648|138/181|4137|
| Buffer only |5203|10384|24656|268/322|3687|

All three: peak 196608 B and four syscalls on mixed. Compact changes only
power storage/reconstruction in synthesis using the first Neon formulation.
Source SHA `df204ecc64fca0be38631b8a0aa8ce6b8e607552c5067069eadc1cba2938e05f`.
It saves 9008 ELF bytes but loses to direct on mixed by 305.5 ns paired and
all-float by 475.5 ns. Direct faster/slower/split in 34/11/28 regions. Compact
vs Neon R2 10/45/18, vs Codex R2 20/40/13, vs assembly 68/1/4. Smallest
mixed image measured here is not fastest on those paired streams. Neon R1 had
the lowest unpaired mixed median among submissions (3006 ns); in matched
pairs Neon R2 beat it by 536.5 ns, and synthesis lost to R2 by 35.5 ns.
No global winner or lower bound on implementation size outside the grammar.

Buffer-only replaces direct span dispatch with staged copies and full-block
flushes. SHA `d492cbd4d81e7e86322a0dd148f628fae8203344a03dc6543116e1cb113133b7`.
At 32768 bytes synthesis saves seven writes and 325.5 ns paired (16/16),
96/167 vs 157/311 µs process CPU. Overall 31/15/27; the mixed numeric case
never takes this string branch, so its differences are not a buffering effect.
Callable sink verification itself still reads the bytes. No elapsed-time test.

## General rules proposed for future trials of source transfer

- Derive required renderers from reachable value kinds. Omit binary64 powers
  for proved integer-only paths, not just because sample values were integral.
  Unknown calls, rebindings or mixed joins require a guarded path or refusal.
  Use bounded digit groups with unsigned magnitude including INT64_MIN. Keep
  negative zero, signed specials and notation cutoffs; a shortest-decimal fast
  path needs an exact fallback at ambiguous interval edges.
- Share read-only tables across reachable uses; price direct, factored and
  arithmetic alternatives separately for cold image, warm throughput and
  compilation. The direct table is not mandatory, and a small ELF alone is
  not the objective. Never import hosted helpers into a no-CRT image.
- Own writable slack before wide stores; guard span lengths and use byte-safe
  aliases. Drain pending output or fill the partial block before a long stable
  span. Direct-write only while the span remains valid and preserve short-write
  suffixes, error ordering and line terminators. Do not combine across an
  observable callback or evaluation failure. Output already committed cannot
  be replayed on recovery.
- Do not recognize stream layouts, descriptors, literal strings, printed
  answers, benchmark arities, sampled exponents, error texts or argument values.
  Precomputed event arrays and fixed diagnostic inputs are trial caller data,
  not compiler rules. The packet does not prove object display-ID behavior,
  argument evaluation, unrelated-source speed, compile cost or JIT applicability.

Hard stop before Gate 5. No ledger change, candidate, or support claim.
