# Tagged CLI numeric conversion — Gate 5 admission

Gate 4 `3ce34d0d` precedes all compiler work. Seven paid attempts, no
additional provider requests. This record proposes a straight-line subset,
not support for the existing general compiler or any of its untrialed leaves.
Private operator directory: `/home/bart/Projects/cli-number-v1-trial-runs/`.

## Proof, counterexamples and recovery

* Read production bytecode, not source spelling. A top-level prototype with
  no captures or children must end with an empty return. Only known globals
  `arg`, `print` and `tonumber`, constants, numeric negation, copies, constant
  integral argument indexing and proved calls participate. Mutating `arg`,
  rebinding a global, a control edge or a different call kills the **entire**
  proof before emission. Failure returns to the unchanged compiler, which may
  reject; it never executes a prefix then replays it. A local alias is a copy
  of its fact. Store results in separate two-word slots so reassigning the
  producer doesn't change an older copy. A trailing open result must be the
  single value from `tonumber`, consumed immediately; an arbitrary variadic
  result cannot be used to infer arity. Print only fixed proven values, in
  order, after all its operands have executed. No compiled answer strings.
* Absent/nil base means automatic parsing; otherwise prove an integral number
  in 2..36. Reject dynamic, fractional, string or out-of-range bases and
  non-string inputs except nil in automatic mode. String literals are sized
  spans (embedded NUL matters); store each referenced pool entry once. Copy
  the script path for `arg[0]`, not the executable name. Unsigned `k < argc`
  guards nonzero argv loads, including negative indexes. Missing automatic
  input produces nil; a missing explicit-base input flushes prior stdout,
  prints the path, **call-site** line and exact bad-argument message to stderr
  and exits 1. Conversion syntax failure instead returns nil. A failing later
  operand cannot leak an earlier tab or text from the same print call.
* Use `cli_print_rt.start` including admitted startup UTF-8 validation of all
  user arguments before stack reservation, TCGETS or output. Reuse the
  admitted stream, unsigned line-number, signed integer, binary64 and span
  renderers. Separate the stderr syscall loop (short writes and EINTR) from
  parsing. No provider objects, `@embedFile`, external calls or interpreter.
* SysV AMD64 v3 parser: tag 0/1/2 plus independent payload. Trim ASCII 9–13
  and 32, require at least one digit and full consumption. The signed decimal
  threshold depends on the sign, and overflow retries as float. Explicit bases
  and automatic unpointed hex wrap modulo 2^64; `0x` isn't a prefix for a
  supplied base. Hex floats retain 16 significant nibbles plus sticky before
  rounding at the final spacing. Exponent saturation exceeds four times the
  source cap plus the binary64 range; suffix syntax still must be checked.
* Use the measured **compact control** (24 anchors, stride 28, bias 342),
  not the dense table or an assertion that compact won every timing. The
  656 bytes of normalized lower endpoints, exponents and exact remainders
  avoid 9+ KiB of dense payload. See `bounds.md` for error and cost. For
  19 significant decimal digits, adjusted decimal order outside −323..309
  is zero or infinity; otherwise q is −342..308. Four unaligned AVX2 reads
  only when at least 128 bytes remain, subtract `'0'`, balanced unsigned
  maxima, saturating subtract 9, sticky OR. A failed block advances nothing;
  scalar parsing handles punctuation, invalid bytes and the final partial
  block. No overread, no padding contract. The high-product lower bound
  leaves <20 high-word units of uncertainty including discarded digits.
  For normal numbers, residues 1004..1024 of 2048 therefore retry at full
  precision. Reduced precision uses exact division, rescanning if sticky.
  Two 48-limb stack integers suffice: 800 digits (<2660 bits), at most
  1123 powers of five, align by bit length then double the remainder;
  a positive decimal power is bounded by adjusted order 309. Midpoints
  terminate within 768 significant digits. An exact tie rounds to even unless
  sticky is set. This is the operator's integer recovery, not a second
  floating conversion. Omit automatic conversion for explicit-only programs.

## Gate 6 — same images

`baseline.mah` saved `profile0/aot-compile` (Safe SHA-256
`935f32afa6154707a96bc45b01289125f75dfd933509e3432c43fd5e586f5513`).
First CPU 3 source-to-publication costs µs / peak KiB: 1 call 350/1492,
256 761/2068, 10,000 20053/27028, 43,690 in 1 MiB 78420/109396,
1 MiB unsupported tail 117499/215188 without publication. `perf record
-e cycles:u -F 3999` over `perf.mah` (12 largest runs, compare each image)
put 13.41% in the inlined compile driver, 11.09% resolver Entry append,
7.96% arena allocation, 6.91% compileExprTo, 6.90% bytecode emit, 5.47%
dominators, 5.29% memset and 1.67% cli_number.compile. Shared frontend
changes are outside this trial. `predictions.md` before the comparison:
reserve assembler streams once from proved operation counts, expect <10%
large compile improvement, reduce peak RSS and stay below 256 MiB even on
refusal. These are measurement targets, not test thresholds.

`profile.mah`, `profile.kRgEdcHw`, 12 alternating AB/BA fresh-process pairs,
CPU 3, wait4 user+system median µs (max–min), peak KiB. Every published
image compared byte-for-byte with its baseline; both versions refused every
unsupported tail without publication. No cache-fill or reuse credit.

| Calls | Initial µs | Reserved µs | Initial → reserved KiB | Faster pairs |
|---|---:|---:|---:|---:|
| 1 |495.5 (338)|395.5 (131)|1492 → 1304|8|
| 256 |918.5 (446)|914.5 (651)|2068 → 2072|6|
| 10000 |19880 (11988)|19176 (7290)|27028 → 24728|8|
| 43690 |75392 (14697)|71982.5 (36398)|109396 → 100760|10|
| reject |121174 (33587)|121986.5 (14757)|215188 → 215192|7|

Retain for the repeatable 8636 KiB peak reduction at the largest accepted
size. Timing spread precludes a blanket speed claim. Rejection still pays for
legacy fallback. Work and storage scale with bytecode, literals and emitted
operands, not repeated literal lengths times alias count; runtime scratch is
16 bytes per conversion plus the fixed stream and parser frame. Runtime scans
are linear per input with bounded exact work, no heap, network or locks.
For a future JIT, immutable callee and string guards, exact base, span lifetime
and conversion tag are reusable. A failed guard must resume before the call,
never replay output. Table and exact-helper costs favor sharing over per-trace
copies; the measured frontend costs do not support running this whole proof
on a hot exit. No JIT change, JIT simulation or JIT speed claim.
## Validation and scoring protocol

With `ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local`, run `just aot-parity-build`,
then `./zig-out/bin/mahina ../cli-number-v1-trial-runs/<script>.mah`:

* `preflight.mah` (`preflight.kaJzW8jm`): compare entire Safe and Fast files
  at identical paths; compare tier-zero stdout/stderr/status on public and
  unrelated cases, bases 2..36, path, missing (including negative), alias
  reassignment, nil base, embedded zero, subnormal, midpoint, 131071-byte
  argument, 6000-byte prior output and a three-digit error line, plus all
  four scale fixtures. Twenty invalid argv classes via trial-startup-args
  fail before output. Eight rejection checks include the unsupported tail.
  All nine prior `images.tsv` pins unchanged. Separate numeric source name
  `123` produced `123` and `291` for automatic and hexadecimal path parsing.
  `differential.mah` (`diff.RpBHjbBn`) checked 10000 additional mixed decimal
  and hex strings against the pinned VM. Zig tests compare **raw tags and
  bits**, including all 651 scale indexes, partial vectors and sticky ties.
* `freeze.mah` binds Safe and Fast and checks every inventory delta is under
  cli_number or the dispatch entry. `transfer.mah` uses original scripts
  from `local.Bl1E00fB`, the frozen seed and trial-number-args. Compare Fast,
  Safe and pre-reservation images at the same path; require the direct shared
  renderer, not legacy leaves. Three compilation and execution pairs each;
  transfer table uses peak RSS, max–min spreads and archived JIT medians.
* `fixtures.mah` and `gate5-score.mah`: CPU 3, nine alternating compilations,
  rotate programs' engines through nine cold/warm runs. Use the verified cold
  helper for ELF and VM script pages, wait4 user+system CPU time, median RSS,
  stat size, separate strace -c and max–min spreads. The callable assembly
  uses a different ABI, so `native absent`. Compare sealed cli-print-v2 Safe
  `39f850a8e8e16502e50df5e9bb50eb2b4510ffb17c579efbb0b0374f27bcdd78`
  and tier zero / `--jit-native` of ReleaseFast VM `f866d193` SHA-256
  `95d357f227346b07384ea296eb7f8457f2f3b0e5fb278b0f08cc2554c37d15e7`.
  The unrelated `aot/whole/examples/{interest,sensors}.mah` are unchanged
  financial and sensor loops with argv 10000 and 30. Both take the existing
  compiler: regression controls, **not** evidence of this proof speeding up
  arbitrary or unseen programs. Independent private results are below.
`half.mah` also generated 5^1075 in decimal for the exact half-minimum
subnormal. Both signs rounded to signed zero; adding a final 1 after 10000
zeroes rounded up. Decimal and hex exponents cancelling 120000 positions
matched. `reuse.mah` (`reuse.LCDohzJm`): 40001 references to one 500001-byte
span in a 980031-byte source produced identical 2035604-byte ELFs, 53208 KiB
peak, 35210–36470 µs compile. No expansion to 20 GB; this checks publication,
not execution of 20 GB of requested scans. Startup launch mode 41 with an
invalid later argument showed `write(2, ..., 56)` then `exit(1)` under strace,
no ioctl or stdout.
## Public and unrelated results

`score5.yD7OSjQs` (nine samples per phase). µs, bytes. Candidate median
peak RSS 196608 B throughout. `report5.mah` rechecked both committed-format
TSVs through `aot/trials/score.mah`: no JIT process failures. All five
public cases used this proof. Throughput is 768 parses; previous refused
radix with UnsupportedOperation and no image. Two previous increases:
integer warm 60 → 61 µs and sensors compile 434 → 442 µs, both inside spread.

| Workload | Compile | Warm/cold | Previous warm/cold | JIT warm/cold | ELF | Calls |
|---|---:|---:|---:|---:|---:|---:|
| integer |239|61/77|60/97|289/902|6663|3|
| decimal |255|64/82|69/111|303/930|6763|3|
| hex |256|65/81|68/100|287/895|6763|3|
| radix |240|60/74|refused|288/899|2487|3|
| throughput |1433|107/151|157/279|1378/1923|63106|3|
| interest |360|79/125|81/129|522/1535|143704|4|
| sensors |442|71/113|71/117|661/1850|146944|5|

`transfer.p3if1Gf2`: 56/56 unchanged scripts matched, no archived JIT
warm/cold median losses. Compile 238–801 µs, files 2481–31362 B, warm
60–312 µs, cold 79–339 µs, 3–4 calls. Mixed 125/150 µs, 23078 B;
precision 900 265/281 µs, 31362 B. Against the 53 available **historical**
previous rows, 53 smaller images and fewer syscalls, 53 lower cold and 52
lower warm medians (length 131071: 214 → 216 µs). Peak RSS lower/equal/higher
27/19/7, increases at length 116507 and precision 400..900, largest at 800
(495616 → 671744 B). Not a universal win or paired comparison with Gate 4.

`just aot-recheck` (`gate5-shared`, `gate5-recheck`, CPU 3) found zero
changed alternatives, counters or images. Historical witness compiler was
byte-identical. Execution ratios above 1.05 on affine/60000, eleven ring and
thirteen rank cases (up to 1.879 rank/n=4000000) are inconclusive: every
range includes 1; see private summary.txt and details.txt. No inference about
standalone performance from this comparison.

`just aot-test` 135/135; `zig build test` 3765 passed, two skipped;
`just fmt-check`, `zig fmt --check aot/whole aot.zig`, and
`./zig-out/bin/mahina aot/cost/test_source.mah` passed. Inventory initially
rejected a test-only numeral import; the oracle now calls the permitted
`arith.toNumber` instead. Final inventory delta 104 including test declarations
and dispatch. `gate5-candidate/SHA256SUMS` verified. Only these 104 deltas enter the seal.

## Independent private scoring

The independent evaluator reported **24/24 passed**: seven unseen timed
programs and 17 boundary/error checks, including long hex-float rounding
and malformed UTF-8 argv. No JIT process failures and no previous-compiler
regressions. Warm process speedups versus JIT were 4.2–8.8× and cold
9.5–13.0×. Against previous where supported, ELF size fell 88.6–95.3%
and compile time fell 26.9–59.7%. These ranges apply to the private suite,
not the public controls or an unrestricted language domain.

Sanitized `private.tsv` and `private.sha256` bind the frozen candidate to
`aot-open-corpus` attestation `ad2ade2619bfda2b97f0276f6da80d0226b1bc9a`.
All 93 legacy operations and leaves remain untrialed.
