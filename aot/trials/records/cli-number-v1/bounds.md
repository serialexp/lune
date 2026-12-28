# Tagged numeric conversion — Gate 4 bounds, not compiler admission

## Necessary work versus finite minima

A nonempty span can be all digits. Changing any byte of such a decimal to
`_` changes the tag to invalid; even if magnitude or a wrapped prefix is
irrelevant, a correct parser must inspect every byte on this path. For the
x86-64-v3 **ordinary contiguous load** model, ≤32 fresh bytes per load gives
ceil(n/32) reads, 4096 at 131071 bytes. This is not an instruction bound for
REP/string instructions or a CPU cycle claim. Conversely a bad first byte
can permit constant work. Leading sign and point/exponent determine both tag
and negative zero; no integer-only replacement is valid on overflow. At a
midpoint the final byte of a long fractional tail can decide rounding.
No general nonzero table-size lower bound: powers can be computed instead.

`aot/bounds/cli-number-v1/search.zig` checks 406 layouts × all 651 decimal
exponents q = −342..308 (after retaining 19 significant digits). Grammar:
contiguous equally sized buckets, any phase, one direct normalized u128
lower endpoint and i16 exponent per bucket, one exact u64 multiplier 5^r,
0 ≤ r < stride. Retain the fallback's existing 28 powers. Since 5^27 fits
and 5^28 does not, stride ≤28. Every phase occurs exactly once in the
stride choices of first anchor. At least ceil(651/28) = **24** buckets;
stride 28, bias 342 attains **432 B** plus the shared 224 B, vs 450 + 224
for synthesis (27, bias 351). Padding, code and unwind cost separate.
The dense grammar instead fixes one 128-bit significand per exponent:
**10416 B**, no exponent table needed. For every q the arithmetic right
shift `(152170*q)>>16` in the specified GNU target matches floor(log2(5^q))
by exact integer enumeration, including negative q. The generator certifies
`M*den ≤ num < (M+1)*den` and bit 127 set for each scaled rational.

The compact witness multiplies normalized m and the remainder exactly,
then takes a lower high product against the bucket endpoint. The dense
witness uses m directly with a zero low limb. Both conservatively disable
the synthesis exact-tie shortcut on this path. Dropped low cross-products
and low×low lose <3 integer units, rounded-down table <1 more. At most two
normalizing shifts leave <16 units of 128-bit error, covered by the 65536
fallback window. A nonzero tail after 19 significant digits is <10^-18
relative, i.e. <19 high-word units; the 20-unit window includes this and
product error. Ambiguity goes to the unchanged exact comparison, not a
second floating rounding. This bound concerns these generated endpoints,
not a proof of every competing algorithm or all emitted code.

Resource model for 128 all-digit suffix bytes: four independent 32-byte
loads, subtract ASCII zero per lane, three binary unsigned maxima, minimum
reduction depth **two** before classification. The tree recurrence examines
every root partition. Exhaustive 256² byte pairs prove max ≤9 iff both are
digits, max zero iff both normalized bytes are zero. The synthesis uses this
balanced tree; loop overhead, branches, prior validation, sticky accumulation,
CPU ports and cache costs are outside this floor. No global optimality claim.

## Matched controls

After d10f9828, regenerate in fresh private directories with:

```text
zig test aot/bounds/cli-number-v1/search.zig -OReleaseSafe
./zig-out/bin/mahina aot/bounds/cli-number-v1/swap.mah <scalar|compact|witness> <fresh-dir>/entry.c
```

The generator verifies the synthesis pin before substitution. `scalar` is
an archive label: removing only the 128-byte decimal suffix loop leaves the
32-byte vector loop and end-overlap checks, **not** a scalar parser. `compact`
and `witness` replace only decimal scaling tables and their consumer with
the minimum-bucket and direct layouts respectively. Independent controls,
not provider repairs. All measurements via the same `just trial-score` and
`just trial-pair` sandbox, seed, CPU 3, flags, caller and protocols as first.md
and revision.md. Private ../cli-number-v1-trial-runs/ contains score.mah,
native.mah, summarize.mah, paired.mah, pairs.mah, raw data and generated inputs:

- scalar `7ff01171ed556cc1ce7230f4264e343fdc5460bca47222a5b97c65d772d61417`
- compact `de3e00044584ff1ada7ccfc52ec4b848fed35c5f818a1e7bf451e59547abbec2`
- witness `abbda458ac234b980537fd64fa7fe3b042d4e70d0a09ca488a9d18dfb0536241`

All three controls matched in all 56 regions and had zero warm/cold JIT
median losses. Per-region counts, ranges, memory and AB/BA differences in
adjacent TSVs; SMT sibling medians zero. Mixed holdout peak 196608 B and
three syscalls, precision=900 four calls. Times below are per 256 parses.

| Control | text / other / ELF B | mixed ns | mixed warm/cold µs | 900-digit ns | 900-digit warm/cold µs | 900-digit peak B | faster/slower/split vs synthesis |
|---|---:|---:|---:|---:|---:|---:|---:|
| Synthesis |7654/1952/22984|1733|89/114|8406|296/320|520192|—|
| One vector |7526/1952/22856|1734|100/121|11382|258/284|520192|12/15/29|
| Compact |7526/1920/22824|1753|78/100|8276|246/285|659456|7/34/15|
| Dense |7398/11904/32688|1694|83/109|7664|245/289|520192|30/7/19|

The four-vector loop saves 3060.5 ns paired at 900 digits (16/16) for
128 B. Compact loses 60.5 ns on mixed and 40.5 ns at 900 versus synthesis.
Dense beats compact by 645.5 ns at 900 and 75.5 ns mixed, but costs **9864 B**
more per ELF. Dense vs compact 29/6/21; dense vs synthesis +9704 B, −636.5
ns at 900, −25 ns mixed. Only dense wins all 16 precision=900 pairs against
both factorizations; it is not the fastest on every input. Whole-process
costs do not show a general payoff for the extra pages. No timings certify a
global minimum. Keep the small assembly control as a footprint comparator.

## Proposed transfer, not implemented

Prove the immutable built-in and argument span, explicit base integral in
2..36 or absent/nil, and byte lifetime through the call. Use a shared pure
span conversion returning an exact tag and bits, not a sentinel integer.
Preserve validation before effects, output order and diagnostic paths. An
unknown callee, non-string or out-of-range base requires existing language
semantics, not silent nil. Separate sign, decimal checked integer and wrapping
base paths; use bounded SIMD only after proving remaining bytes, propagate
sticky information and use exact fallback at uncertainty. Prefer the mixed
synthesis factored strategy over dense by default: over 9 KiB saved for a
small mixed cost. Price dense separately only with independent evidence of
sustained throughput. No shape recognizer, provider blob or new untrialed
arithmetic. Proof, recovery, unrelated/private workloads and compile-speed
work remain Gates 5–6. No change to the compiler or live JIT here.
