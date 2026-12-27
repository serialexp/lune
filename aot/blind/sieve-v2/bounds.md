# Sieve v2 — how much of the last block must run?

2026-12-27 · [Frozen task](TASK.md) · [Reference audit](round-1.md#codex-source-audit) · [Synthesis](synthesis.md) · [Search](../../bounds/sieve/search.zig)

## Limits of the claim

For the general contract, the caller must get a result depending on the runtime
argument (2 and 3 already distinguish it), with 283,146 distinct counts, hence
at least 19 bits of result capacity. The implementation must return control to
the caller. No mark store, table load, prime test, vector operation or loop is
intrinsically required. The caller's timed result store is not a callee store.
A literal one-bit-per-odd map alone takes 250,000 bytes; that rules out this
static layout, not other encodings or computation. No global ns bound follows.

## Exact work within one family

`just trial-sieve-bounds` profiles the entire domain, not the timed values.
Hold the R1 directory, ascending prime order, eight lanes per vector, small
path, zero remainder exit and last tier fixed. Choose three strictly increasing
cutoffs from 1..29 vectors. The last tier executes 30 vectors below the block
containing the 241st odd prime's square, 38 otherwise. Minimize the number of
vector strikes summed once per large partial block. Each of the 62,436 blocks
has exactly 62 nonempty queries (two for each remainder 1..31), so multiplying
by 62 gives total vector work over the contract. This is not a pooled timing.

The independent odd-only sieve records the first vector striking each composite
from p². The maximum over a block's certified slots is necessary (a shorter
prefix misses that composite) and sufficient (no prime itself is struck here).
The first adequate tier is cheapest. Recompute all prefix deltas, including
padding; deltas ≥12 force the last tier by the fixed code format. Two histograms
separate the square threshold. Every increasing triple occurs once in the
nested loops: C(29,3) = 3,654. No allocation per trial: 2,000,128 bytes of
reused offline marks, two 39-bin counter arrays per profile, one sieve and
at most 285,012 bin visits per search, no per-candidate I/O.

| Certification | Unrounded floor with forced tags | R1 cuts 8/16/24 | Unique minimum 10/17/25 |
|---|---:|---:|---:|
| All 32 positions | 1,040,393 | 1,290,212 | 1,281,051 |
| Only 31 observable positions | 1,028,166 | 1,277,312 | 1,269,232 |

The unrounded relaxation grants free per-block cutoffs except forced tags.
The best legal schedule still spends 241,066 extra vectors over that floor.
For V executed vectors the fixed AVX2 template needs V low multiplies, V
right shifts, V high multiplies, V variable left shifts and V−1 binary ORs
before horizontal reduction, plus 2V 32-byte constant operands for factors
and primes. Thus at least 5V−1 vector arithmetic instructions and 64V operand
bytes in this template, not DRAM traffic. With sustained ceilings A such
instructions and L load bytes per cycle, the steady resource floor is
max((5V−1)/A,64V/L) for V>0. It omits dispatch, branches, reduction and the
multiply → shift → multiply → shift dependency. No calibrated cycles or
ordering prediction from this bound. Different layouts, prime permutations,
non-prefix tests or algorithms are not covered.

## Controlled witnesses

Starting from `post-fix/codex-r1/entry.zig` (`8fe5d08c3a92`), change only
`limits` from `{64,128,192}` to `{80,136,200}` for `cut` (`b7ee0b118882`).
For `live` (`c4284daa8fd9`) additionally clear bit 21 of `u` and bit 31 of `v`
**only** in the three cutoff tests, never in the prefix sum. The last odds
of three successive blocks are 63,127,191 mod 192: divisible by 3, 6×21+1,
6×31+5 respectively. The high slot never reaches BZHI because m≤31. When
it becomes visible the next prefix already includes it. Both variants leave
the fixed-point error bound, ABI and instruction set unchanged.

Both independently passed `all.zig` on all 3,999,999 inputs. Same disassembly
between the two challengers, including 38 copies of each of the four strike
operations, one saved RBP, no calls. Both retain 1,447 text and 65,524 static
bytes including unwind. The second change affects directory contents, not
runtime instructions. No submission or private scoring inputs were edited.

**Retain Codex R1.** Even 1.63% less vector work did not improve the mixed
or square medians consistently. Both challengers improve 444,446 and 888,890
but lose at 2,222,223 and 2,666,667. At 3,111,111 the live-slot variant
also improves both orders (18.75 vs 21.25/21.38 ns); the full-slot variant
does not. These are regional trade-offs, not proof of a fastest kernel.

Private archive `/home/bart/Projects/sieve-v2-trial-runs/`: from the project
root run `zig-out/bin/mahina ../sieve-v2-trial-runs/cut/report.mah live`
(or `cut`) to read existing data. `cut/verify.mah`, `score.mah`, `pairs.mah`
use the isolated probe, `just --no-deps trial-score` (operator/control) and
`trial-pair` respectively, after building trial tools. Same original judge,
seed, CPU 3 and eight-call caller. Each table shows median ns/call for
challenger / R1, then median [min,max] of paired R1/challenger ratios (>1
favors challenger). Each order starts a separate 16-pair alternating block.
Standalone: five process medians [min,max]. Do not pool blocks.

### cut — median sibling activity 0% / 25%

| Region | Challenger first | Ratio | R1 first | Ratio | Standalone |
|---|---:|---:|---:|---:|---:|
| n=2 | 11.25 / 11.25 | 1.000 [1.000,2.222] | 11.25 / 11.25 | 1.000 [0.643,1.011] | 11.25 [11.25,23.75] |
| n=444446 | 15.00 / 16.25 | 1.083 [1.083,1.925] | 15.00 / 16.38 | 1.092 [0.824,1.167] | 15.00 [15.00,23.75] |
| n=888890 | 15.00 / 16.25 | 1.127 [1.083,1.917] | 15.00 / 16.38 | 1.092 [0.875,1.171] | 15.00 [15.00,23.75] |
| n=1333334 | 18.75 / 17.62 | 0.940 [0.933,1.667] | 18.75 / 18.75 | 1.000 [0.785,1.000] | 18.75 [18.75,28.75] |
| n=1777778 | 18.75 / 17.62 | 1.000 [0.933,1.667] | 18.75 / 18.75 | 1.000 [0.795,1.064] | 18.75 [18.75,28.75] |
| n=2222223 | 15.00 / 13.88 | 0.925 [0.917,1.909] | 15.00 / 15.00 | 0.963 [0.706,1.000] | 15.00 [15.00,23.75] |
| n=2666667 | 15.00 / 13.75 | 0.921 [0.917,1.750] | 15.00 / 13.88 | 0.925 [0.745,1.009] | 15.00 [15.00,23.75] |
| n=3111111 | 21.38 / 21.38 | 1.000 [0.900,1.506] | 22.50 / 21.94 | 0.947 [0.818,1.059] | 22.50 [21.38,32.62] |
| n=3555555 | 21.38 / 21.31 | 0.994 [0.944,1.561] | 22.50 / 21.38 | 0.997 [0.818,1.059] | 22.50 [21.38,31.25] |
| n=4000000 | 11.25 / 11.25 | 1.000 [0.910,2.222] | 12.50 / 12.50 | 1.000 [0.714,1.111] | 12.50 [12.50,18.75] |
| n=1000000 | 11.31 / 11.31 | 1.000 [0.900,2.198] | 12.50 / 11.94 | 1.000 [0.667,1.111] | 12.50 [11.25,18.88] |
| mixed | 16.25 / 16.25 | 1.000 [0.929,1.777] | 16.38 / 16.38 | 1.008 [0.778,1.077] | 17.50 [16.25,21.38] |
| small | 11.25 / 11.25 | 1.000 [1.000,2.222] | 11.25 / 11.25 | 1.000 [0.750,1.111] | 11.25 [11.25,18.75] |
| square | 17.50 / 17.50 | 1.000 [0.778,1.832] | 17.50 / 17.50 | 1.000 [0.738,1.069] | 17.50 [17.50,26.25] |

### live — median sibling activity 0% / 0%

| Region | Challenger first | Ratio | R1 first | Ratio | Standalone |
|---|---:|---:|---:|---:|---:|
| n=2 | 11.25 / 11.25 | 1.000 [0.692,1.344] | 11.25 / 11.25 | 1.000 [0.750,1.000] | 11.25 [11.25,11.25] |
| n=444446 | 15.00 / 16.25 | 1.083 [0.929,1.342] | 15.00 / 16.25 | 1.092 [0.812,1.180] | 15.00 [15.00,15.00] |
| n=888890 | 15.00 / 16.25 | 1.083 [0.867,1.417] | 15.00 / 16.25 | 1.083 [0.861,1.182] | 15.00 [13.75,15.00] |
| n=1333334 | 18.75 / 17.62 | 0.966 [0.778,1.071] | 18.75 / 17.62 | 0.993 [0.789,1.064] | 18.75 [18.75,18.75] |
| n=1777778 | 18.75 / 17.56 | 0.996 [0.933,1.340] | 18.75 / 17.62 | 0.966 [0.789,1.064] | 18.75 [17.62,18.75] |
| n=2222223 | 15.00 / 13.75 | 0.917 [0.733,1.000] | 15.00 / 13.75 | 0.917 [0.733,1.000] | 15.00 [13.75,15.00] |
| n=2666667 | 15.00 / 13.75 | 0.917 [0.786,1.081] | 15.00 / 13.75 | 0.925 [0.688,1.081] | 15.00 [13.75,15.00] |
| n=3111111 | 18.75 / 21.25 | 1.133 [0.895,1.286] | 18.75 / 21.38 | 1.140 [0.942,1.277] | 18.75 [18.75,18.75] |
| n=3555555 | 21.25 / 21.25 | 1.000 [0.944,1.059] | 21.38 / 21.25 | 0.997 [0.857,1.059] | 21.38 [21.25,23.75] |
| n=4000000 | 11.25 / 11.25 | 1.000 [0.900,1.111] | 11.25 / 11.25 | 1.000 [0.692,1.111] | 11.25 [11.25,11.25] |
| n=1000000 | 11.25 / 11.25 | 1.000 [0.900,1.111] | 11.38 / 11.25 | 0.989 [0.643,1.099] | 11.25 [11.25,11.38] |
| mixed | 16.25 / 16.25 | 1.000 [0.760,1.008] | 16.25 / 16.31 | 1.000 [0.765,1.077] | 16.25 [16.25,16.38] |
| small | 11.25 / 11.25 | 1.000 [0.744,1.000] | 11.25 / 11.25 | 1.000 [0.744,1.011] | 11.25 [11.25,11.25] |
| square | 17.50 / 17.50 | 1.000 [0.773,1.077] | 17.50 / 17.50 | 1.000 [0.778,1.077] | 17.50 [16.25,17.50] |
## What unchanged source would have to prove

The [script](../../../bench/sieve_int.lua#L23-L43) is not the packet. Keep
argument access, conversion, defaulting, clamping, formatting and I/O in
source order. Specialize the count only. None of the following are established
by observing benchmark calls.

| Native effect or omission | Required evidence | Counterexample and recovery |
|---|---|---|
| Pass one u32, return an integer | At the call after clamping, prove or guard integer 2..4,000,000, loop steps positive, i+i and final increments exact and count representable. | Float loop or 4,000,001: call original with evaluated operands, never parse or clamp twice. |
| Remove private marks and writes | Fresh plain unaliased table, no escapes, metamethods, intermediate reads by observers or observable allocation effects. Preserve required GC, error and replay behavior. | Retained marks, visible allocation failure or trace events: reject elision before allocation; keep original execution where those events matter. |
| Replace nested loops by ranks | After scanning through i, later marks are false exactly on multiples of already visited primes. Induct using the least prime factor; writes only clear and the sole reduction counts survivors. | A flipped mark, different start/stride or extra reduction breaks this invariant: decline rewrite, not a late guard after mutations. |
| Odd coordinates and direct small mask | Only even prime is 2. q=(n+1) div 2, b=q div 32 and m=q mod 32; replace 1 by 2 only for n≥2. Index bounds include b=64 at 4095 and b=62500,m=0 at the top. | n=1 or indexing the last block as partial: reject domain or invalid layout. Test both sides of each boundary. |
| Indexed load, SHRX, tag branches and base | Independently certify every row minimum fits u16, each delta fits 0..27, the shift is 16..58 and code is delta+12×tag with tag=3 mandatory for delta≥12. Recover by subtracting 12×min(code div 12,3) even for m=0. | Delta 12 tagged zero aliases tag one. Reject the image on overflow, missing padding or insufficient cutoff. |
| AVX2 reciprocal strikes, OR and POPCNT | Require v3. For each p the first hit is ((p−1)/2−32b) mod p. Prove the half-turn bias and <0.27-slot error [as audited](round-1.md#codex-source-audit), unsigned high multiply, zero on shifts ≥32 and OR idempotence including padding. Check coverage against independent marks and the last-tier square boundary. | Masking shift counts mod 32 creates false hits; using a partial prefix sum omits the high odd. Reject mismatched semantics or unsupported ISA before dispatch. |

Next gate: reproduce the reference from explicit semantic effects, compare
relocated code **and immutable data**, then derive those effects from the
unchanged program with independent rejection tests. No compiler or JIT
change here. The reusable question is how to certify private monotone writes,
rank summaries and demanded bits, not how to recognize this script. Building
the full directory during tracing is not justified by these execution timings.
