# CLI print v2 — source transfer and independent scoring

Gate 4: `56a8862b`, including finite bounds, controlled swaps, and measured
exceptions. No provider attempts beyond those seven. Only this narrow
straight-line source domain is proposed, not general CLI support or a claim
that previous untrialed machinery is now supported.

## What transfers

* The production parser and bytecode compiler still run. Walk a top-level
  prototype once; track only literals, pure register copies and numeric
  negation (Mahina wrapping integer negation or sign reversal for floats).
  Retain the original constant-pool index across aliases. A direct global
  `print` must reach its exact zero-result call, with fixed arity and every
  argument known. No children, captures, global writes, branches, dynamic
  lookups, object identity, calls in argument position, or arbitrary
  operations. A rebind, unknown value or different effect invalidates the
  **whole** plan before emission. Fall through to the unchanged compiler;
  no output can have escaped, so no replay, guard or compensation is needed.
* Static calls become direct relative calls, not prefilled text or a generic
  event interpreter. An integer is still an i64 at runtime, including
  INT64_MIN (negate to unsigned magnitude), and a float is still raw bits.
  Emit a shared reciprocal-divide/by-100 digit-pair routine only if a number
  is reachable. Omit the signed entry unless needed and omit all float code
  and power data when there are no f64 arguments. String, nil and boolean
  literals are immutable byte spans, never C strings. Reuse pool storage
  across copies, including repeated long strings. No compile-time conversion
  of numeric arguments. Tabs depend on argument position, not byte count;
  empty arguments and empty calls matter.
* Binary64 uses the synthesis's full Schubfach round-to-odd interval, even
  at the edges where its cheaper approximation needs a fallback. Open bounds
  for odd significands, asymmetric lower interval at powers of two except
  the least normal, and nearest-even midpoints are required. Strip trailing
  zeros without moving the decimal point. Preserve the sign of zero and
  nonfinite values; use positional exponents -7 through 20 inclusive.
  Fixed logarithm products use signed 64-bit arithmetic. The same 617
  upward-biased factors are produced by both layouts: static **1–255**
  float uses select 24 192-bit anchors plus 27 normalized limbs (792 B),
  **256+** select direct 128-bit lookup (9,872 B). Count uses, not distinct
  numbers or examples. This is an explicit heuristic: spend 9,080 extra
  bytes only once that is less than 36 bytes per use. Gate 4 found direct
  faster on mixed and all-float pairs, but no measured universal crossover.
* At entry, `cli_print_rt.start` first emits the admitted `cli-startup-v1`
  prelude (`2c4b5902`). Runtime argc, strict argv validation, error status,
  stderr and retries precede even TCGETS and stack reservation. The first
  800 bytes at offset 176 matched the sealed startup ELF on every fixture.
  This is composition of two trials, not argv handling by the print packet.
  `cli_print_rt.zig` isolates Linux startup/TCGETS, write and exit. Private
  stream registers own a 4096-byte block plus 64 bytes of slack. Numeric
  writes fit <32 bytes including sign; on overflow flush one full block
  then move the suffix back. An immutable span of at least 4096 bytes can
  go direct when empty, or after a drain if held+length >=8192. Otherwise
  fill the partial block first: draining a short prefix before each 4096-byte
  span would violate the unrestricted call budget. Flush on print boundaries
  in terminal mode and at completion. Retry EINTR and positive short writes
  only on the unwritten suffix; zero or another negative return exits 2.
  There is no diagnostic event in the accepted source subset. A future
  fallible producer must drain stdout before a diagnostic and never repeat
  committed writes. This does not implement general errors, argv, loops,
  dynamic conversions, object rendering or unrelated runtime capabilities.

## Validation protocol

Prediction before validation: direct output should beat JIT process startup;
no guaranteed advantage against the previous constant-output compiler.
Integer and string images should not pay for float tables. Compile work and
space should scale linearly in instructions, literal bytes and arguments,
not in repeated output bytes. No network, locks, per-item heap objects or
runtime allocations. Keep peak compiler RSS below 128 MiB for a one-MiB
ordinary repeated numeric source; this is a measurement budget, not a test.

Private operator directory: `/home/bart/Projects/cli-print-v2-trial-runs/`.
`fixtures.mah` defines signed widths, 322 shortest/special floats, mixed
binary tabular output, and repeated buffered strings plus 4096 and 32768
byte spans. Unrelated `local_copy` and `reader_limit` are the unchanged
pre-existing scripts at `aot/whole/test.mah:34,390` (local reassignment
through aliases and an exactly one-MiB input ending in `print(7)`). They
are not blind or evidence of unrelated production speed. Only independent
private scoring can test unseen programs.

`gate5-score.mah`: CPU 3, archived `dense-loop-v1-trial-runs/gate5-baseline/`
`aot-compile-safe` and `mahina` (tier 0 and `--jit-native`); primary Safe
compiler per `build.zig` and `history.mah`, Fast peer for parity. No matching
standalone hand-written reference for these source scripts; the packet
assembly consumes a different descriptor ABI. Alternate nine compilation
pairs and rotate execution order across nine cold/warm pairs, rejecting
any output, stderr, exit or deterministic-image mismatch. Use `measure.c`
wait4 user+system CPU ns, median peak RSS in bytes, `cold.c` verified file
pages for executable plus VM source, separate `strace -c` counts and stat
file sizes. Spreads are max minus min. Affinity is not isolation.

## Transfer verification

`preflight.zgySItdO` vs `preflight.WBOPQH2r`: all ten sources, Safe and
Fast byte-identical at each path, identical to the initial prelude-enabled
baseline, exact tier-zero stdout/status/stderr. All nine prior image pins
unchanged. New emitter: no `@embedFile`, imported leaf, host renderer or
precomputed output. Test-only executable mappings use nativegen_mcode.
Both power layouts compared against tier zero across all binary exponents,
both signs, edge and sampled mantissas. Stream tests exercise 129 KiB,
line/full mode, binary bytes, short writes, EINTR, zero and fatal failures.

`transfer.nBOoQ8St` / `transfer-regions.tsv`: 73 original scripts from the
frozen trial all match tier zero on argument `x`. **All 73 contain a dynamic
`if arg[1]` guard**, so all take the existing compiler, not this proof. The
second column of results is an additional controlled measurement, not an
unchanged-source win: remove only that wrapper, retaining the event literals.
The error producer stays outside the domain. Twelve arithmetic special-value
streams still fall back (division is not a literal load). The remaining 60
use the new path, have the same 800-byte startup prefix and same image as the
saved pre-optimization compiler. Each has three fresh compiles, three cold
and warm executions, maximum RSS, separate strace, and exact output. As in
the trial, injected faults and line mode are callable tests; a redirected
process does not simulate a terminal. No pooled domain speed claim.

## Gate 6: time and space to identical images

CPU 3, `profile-resume/aot-compile` Safe SHA-256
`310fb2f20467fdb567477b43655018360eb8dc2554bce6d1183d3d6fbde35b25`.
This baseline includes the mandatory prelude. Earlier prelude-free images
and timings are not comparators. First fresh compile CPU µs / RSS KiB:
p1 418/1248, p256 567/1632, p10000 13572/13152, largest 38112/51552.
`perf-resume.mah`, 12 fresh 41943-call compiles, cycles:u period 100003,
compiler-image samples only: `bc_liveness.effectOf` 16.04%, arena allocation
9.17%, addConstant 8.37%, memset 7.59%, memcpy 4.65%, cli_print.compile
1.66%. Shared frontend and liveness are outside this change. No proof bypass.

Within the print plan the large union payload charged a slice plus offset and
first-use flag to every operand, including numbers and line ends. Instead
retain a u32 pool index and u32 offset (bounded by the 1 MiB source and u16
pool indexes), putting first-use in the union tag. Nil and booleans use three
synthetic pool IDs. The source constant pool lives through emission. This
reduces each plan slot from 40 to 16 B; no per-operand allocation. An explicit
alias test checks first-use offsets and binary strings. Repeated output is
not stored as text. The body, table choice and fallthrough proof are unchanged.

`profile.PPqJdhQT`, 12 alternating compilation pairs per source; all 96
ELFs equal to their frozen targets. No cache, one read through publication
per process. CPU µs median (max−min), paired new−old order medians and RSS
KiB. p1/p256/p10000 include a common mixed prefix and the indicated repeated
numeric calls; largest is 1048575 source bytes and a 851219 B ELF.

| source | baseline | compact | Δ AB / BA | RSS before → after |
|---|---:|---:|---:|---:|
| p1 |558.5 (634)|588.5 (271)|−32 / −12|1184 → 1260|
| p256 |673.5 (228)|643 (290)|−63.5 / −9.5|1568 → 1644|
| p10000 |10500 (4649)|10367 (6378)|+451 / +360.5|13088 → 12396|
| largest |40551.5 (8250)|39645.5 (14945)|−1387 / −1910|51488 → 48492|

Retain for the measured 2996 KiB reduction at the upper boundary; small
sources rose 76 KiB, and p10000 lost in both paired orders despite the lower
unpaired median. No general compile-time speed claim. `adversarial.6YsXaBu7`:
a 500000-byte literal reused by 50000 calls produced the same 1601298-byte
image three times (48187 µs median, 59052 KiB); an unsupported final effect
after 10000 calls rejected without publishing (12753 µs, 25452 KiB).

JIT hypothesis only: a trace might reuse byte-span and integer renderers under
exact type, global binding and sink guards. It would need a precise committed
output frontier, recovery without duplicate bytes and table lifetime across
trace invalidation. Full-source planning, liveness and a dense power payload
are not justified inside a hot trace budget by these measurements.

## Whole-program results before private scoring

`score5.S6EV6WaP`, load averages 41.12 / 28.77 / 32.06 before scoring.
All six programs matched the reference outputs, Safe/Fast and the saved
Gate 6 ELFs. `score.mah` accepted both suites, zero JIT process losses. Peak
process RSS 196608 B throughout. Median times in µs, full ns and spreads in
public.tsv and unrelated.tsv. Calls include execve and omit nonreturning exit.

| program | warm/cold | previous | JIT | compile / previous | ELF B / previous | calls / previous |
|---|---:|---:|---:|---:|---:|---:|
| signed_widths |110/148|119/158|694/1599|489/467|2450/2612|3/4|
| shortest |154/215|148/185|859/1848|591/631|18799/9046|3/4|
| report |104/148|98/127|589/1539|440/443|4006/3008|3/4|
| raw_stream |163/230|187/303|1153/2237|992/1526|42210/180729|38/50|
| local_copy |114/170|109/144|650/1592|478/455|1302/2143|3/4|
| reader_limit |131/208|141/185|1944/3099|1830/1784|1630/2132|3/4|

Twelve increases vs previous. Numeric rendering now runs in the executable,
not as precomputed stdout. `shortest` pays for the dense table (+9753 B
image); `report` carries the compact table and mixed renderers (+998 B).
Both lost warm and cold; this does not establish the best table threshold.
`local_copy` lost warm and cold despite its smaller image. `reader_limit`
lost cold. Compile increases for signed_widths, local_copy and reader_limit
include proving the plan and emitting direct code and fixups. All ten timing
increases fall within both arms' spreads; no causal timing claim. The long
span case reduced image size by 138519 B and traced calls by 12. This is
not evidence that every print-heavy program improves.

The raw invalid argument check on the alias fixture returned status 1, no
stdout, exact 56-byte diagnostic. Separate strace write injection: zero and
ENOSPC stopped with 2, EINTR repeated the same request and delivered exactly
one line. No change to inherited signal disposition. The existing source
suite also checked direct/alias image equality and the unused invalid final
argument before output. No legacy operation or leaf is certified here.

Shared recheck `gate5-resume-shared` → `gate5-resume-recheck`, CPU 3:
identical witness compiler hash and no changed selection, counters or images.
This is a control, not measurement of the whole-script compiler. Every run
ratio above 1.10 spanned 1: ring t=2276 1.199, t=3186 1.184, n=0 1.182,
n=444444 1.349, n=888888 1.207, rank n=2 1.241 and mixed 1.142. No
compile median ratio exceeded 1.10. These differences are inconclusive.

## Independent scoring

@stormy-wolf reported **16/16** checks passed: seven unseen timed programs
and nine formatting and boundary oracle checks. No JIT process failures or
reported leakage. Candidate/JIT comparisons favored the candidate by
4.0–13.1× warm and 9.0–13.4× cold. The public `aot-open-corpus` attestation
`e3e1f23538c549d6765371fe2e082fa7ee2614d9` binds the seven opaque IDs and
private.tsv digest to this candidate. Five samples per timed metric.

All 15 private increases were against `previous`. Positive differences only,
candidate minus previous; dashes mean no increase. See private.tsv for the
full medians, spreads and other engines.

| opaque ID | warm µs | cold µs | compile µs | ELF B |
|---|---:|---:|---:|---:|
| priv_207dd48e6b43 |27|7|—|1285|
| priv_316f976dbd6b |342|331|—|—|
| priv_5f46e1904c0d |65|58|—|—|
| priv_719647eb0d6f |7|20|—|533|
| priv_86b5800471e1 |4|—|42|—|
| priv_d05eb63dd2b1 |59|—|—|—|
| priv_fe9ee20d29a0 |38|106|—|—|

All seven warm medians rose versus previous, even though syscall counts
fell on all seven. In particular the 65 µs warm increase on priv_5f46e1904c0d
exceeds both arms' spreads. Do not treat these losses as uniformly noise.
The previous compiler pre-folded constant numeric print arguments into static
stdout text. This path instead emits the trialed runtime renderer, moving
work into execution and carrying the required code and tables in the image.
That trade-off does not identify which inputs or instructions caused any
opaque row. Six private compile medians and five image sizes fell. No claim
that runtime rendering beats folding on constant output generally.
