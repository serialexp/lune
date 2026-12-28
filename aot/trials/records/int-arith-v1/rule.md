# Tagged arithmetic — Gate 5 admission and Gate 6

Gate 4 `40e1a12d` and its independent review precede compiler work. No new
requests. Admission covers only the 124 inventory changes in this seal.
Operator archive: `/home/bart/Projects/int-arith-v1-trial-runs/`. No change
to the live JIT, monolithic lowering, VM, or legacy leaves.

## Proof and recovery

* Top-level production bytecode only, no children or captures, empty terminal
  return. Prove immutable print, arg, tonumber, math and math.floor; carry
  identities across moves. Literal operands include register/constant and
  constant/register forms in source order. A store, unknown global, control
  edge, unsupported operand or callee invalidates the entire plan before any
  output. The previous compiler may independently accept a different program;
  that is not support under this rule. Open results must immediately feed
  a call and have a proved single value. A result names an immutable pair
  of words, not a mutable source register. Print only after its operands
  complete: no tab or output prefix from a failed call.
* Reuse the admitted argv UTF-8 prelude before TCGETS, span converter and
  print runtime. The number modules have visibility-only changes. Preserve
  `arg[0]` as the script path, guard nonzero signed indices by unsigned argc
  comparison, allow only integral constant 2..36 or nil/absent bases. Missing
  explicit-base input fails at the conversion line; automatic missing or
  syntactically invalid input yields nil. Values remain tagged through all
  operations: zero cannot be a missing-value sentinel.
* Direct calls select operation and known operand kinds at compile time;
  only referenced bodies are emitted. No generic opcode dispatcher. When
  both tags are unknown their AND distinguishes homogeneous integers from
  homogeneous binary64, OR=3 proves mixed promotion; otherwise fault before
  any divisor check. A single unknown tag needs one classification. Static
  string/boolean/nil misuse preserves the leftmost bad type. Flush prior
  stdout, emit exact path/line stderr and exit 1. Arithmetic diagnostics end
  in `at path:line`; floor and tonumber errors start with the location.
* Integer +, −, × and negation wrap. Before IDIV unsigned y+1 ≤1 selects
  zero (error) or −1 (wrap quotient, zero remainder) without trapping.
  Correct only nonzero remainders of opposite sign. No runtime power guard.
  `/` always promotes. Use ordered scalar FP and independent operations;
  NEG flips sign only. FLOOR rounds down and tests the indefinite conversion
  sentinel against exact −2^63, retaining +2^63, infinities and NaNs as floats.
* Floating MOD follows the bounded synthesis, not `x-floor(x/y)*y` (wrong
  for 1e300 and 7, or 5 and infinity). Handle exceptional multiply/divide,
  preserve signed zero and add y once only for strictly opposite signs.
  Tiny encodings are integer units of 2^-1074. The explicit FMA computes
  the exact residual only below the proved quotient cutoff, with overshoot
  repair. Larger ratios use normalized significands, single DIV, ≤6 reciprocal
  steps or 3–6 squarings as checked in bounds.md. No contraction of separate
  language operations. No provider blob, mutable tables or runtime heap.

## Verification and matched programs

`ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local`, `just aot-parity-build`.
`preflight.mah` (preflight.i7D0koHQ), `probe82.mah` (transfer.r6ky9Npv),
`cross5.mah` (cross5.c6HOjURE). Safe and Fast emitted identical images.
Compared stdout, stderr and exit with fixed f866d193 Fast, including 864
operand combinations, both extreme integer traps, split rounding, nil and
bad arguments, huge and subnormal MOD, infinities, NaN, −0, floor bounds,
prior prints, aliases, missing base inputs and 20 invalid UTF-8 argv cases.
Checked write order by strace for all four error regions. All nine historical
image pins unchanged. Unit tests also check explicit left-first NaN priority
(Debug arithmetic may commute two NaNs), 32768 raw remainder pairs, gaps
0..2097, poisoned unused tags and proof refusals. `just aot-test` 139/139;
`zig build test --summary all` 38/38 steps (cached suites), `just fmt-check`,
`zig fmt --check` on all 11 affected Zig files and `aot/cost/test_source.mah`
passed. Admission gate deliberately not run against an unsealed candidate.

`freeze.mah` saved gate5-candidate/; `sha256sum -c SHA256SUMS` and fresh
inventory verified. 124 inventory deltas: 108 new, 15 visibility-only, one
dispatch hook. No dropped identities. `transfer.mah` (transfer.hoqutu8m)
regenerated inputs from the trusted judge and seed local.6w61DMcN, checked
unchanged source, shared code maps, Fast and pre-reservation images and
three fresh Safe compiles per region. 82/82 matched, no warm/cold median JIT
loss. Compile 211–1008 µs, warm 47–89, cold 62–120, peak 196608 B, ELF
7098–37107 B, 3–8 calls. Previous matched 14, refused 68. For the 14,
candidate warm/cold, size and syscall counts were lower on every row;
RSS lower on 13 and equal on one. Full spread in transfer-regions.tsv.

`gate5-score.mah` (score5.Thv8Lh0N): CPU 3, nine rotated process pairs
and alternating compiles, wait4 user+system, verified file eviction, strace
separately. Previous sealed 01d1cd90 Safe, tier0/JIT fixed f866d193 Fast.
`report5.mah` ran score.check on both TSVs. No JIT process failure. No
contract-identical standalone reference for these scripts; native absent.
All seven public cases previously refused without publication. All candidate
RSS medians 196608 B. Times in µs; size in bytes.

| Program | Compile | Warm/cold | JIT warm/cold | ELF | Calls |
|---|---:|---:|---:|---:|---:|
| small |247|65/78|292/878|7065|3|
| wrap |248|57/73|293/849|7868|3|
| divmod |264|60/76|287/879|8996|3|
| float |266|57/76|305/857|9496|3|
| mixed |1125|113/152|1076/1663|98613|4|
| huge |1027|128/176|1234/1839|94573|3|
| floor |262|60/80|294/888|8996|3|
| interest |337|78/119|483/1483|143704|4|
| sensors |386|63/108|639/1791|146944|5|

The unrelated examples still use unchanged legacy code, not a speed claim
for this rule. Both ELFs compared identical to previous. Three increases:
interest warm 76→78 (spreads 9/19), cold 118→119 (15/28), sensors cold
106→108 (25/22). All are inside spread; retain all three for admission review.
`just aot-baseline` / `just aot-recheck ... 3` (shared-before, shared-after)
produced identical shared-tool hashes, no alternative, image or work changes.
Ring single-run ratios 0.616–1.763 are inconclusive (ranges straddle 1);
paired ring batches 0.977–1.005. Rank n=1000000 1.110 [0.900,2.122] also
inconclusive. This shared tool does not exercise the new whole compiler.

## Gate 6 — time to the same image

`predictions.md`, `baseline.mah`, `profile0/` initial Safe e54258d1…:
1 MiB 84106 µs/138776 KiB, unsupported tail 103239 µs/209624 KiB. CPU 3
`perf record -F 999 -g` over `perf.mah`, twelve largest compiles with byte
checks: resolver Entry append 11.54%, arena allocation 10.45%, compile driver
9.76%, memset 8.34%, compileExprTo 6.94%, bytecode emit 6.75%, arithmetic
compile 2.53%, arithmetic emission 1.79%. Do not change the shared frontend
in this trial. Reserve code and fixups from proved operation/result counts
rather than repeatedly growing arena buffers. `profile.mah`, profile.HyNPo8t6,
12 alternating fresh-process pairs each, same source path, every successful
image byte-compared; every late rejection checked for no publication.

| Statements | Initial µs (spread) | Reserved µs (spread) | Peak KiB before→after | Faster pairs |
|---|---:|---:|---:|---:|
| 1 |208 (82)|197.5 (97)|1496→1304|9|
| 256 |667.5 (42)|645.5 (60)|2456→2264|10|
| 10000 |21328.5 (1758)|20575 (2635)|37400→34328|11|
| 1 MiB |83830.5 (6900)|76811 (3909)|138776→119960|12|
| 1 MiB rejected |103987.5 (3850)|103968.5 (16398)|209624→209624|6|

Retain for 18816 KiB less peak RSS and 12/12 faster at the boundary, not a
blanket timing claim. Proof and emission scale linearly in bytecode and
literal storage with a bounded opcode/tag body set. Runtime uses 16 bytes per
result, a fixed stream and bounded parser scratch; no locks or network.
Unrolled source still grows code and slots linearly. Refusal still pays for
legacy fallback. JIT hypothesis only: guard builtin identity, exact tags,
zero/−1 and ordered FP, recover before effects with original PC and live
operands. The 211–1008 µs whole compiles, parser and cold MOD paths are not
per-trace budgets; reuse local guards, not whole-source analysis. No JIT
implementation or broad language speed claim here.

## Independent private scoring

The frozen candidate passed 21/21 unseen checks: seven timed programs and
14 boundary/error checks. Zero warm or cold JIT median losses and zero
previous regressions; the previous compiler cleanly refused all seven timed
programs. Sanitized private.tsv and private.sha256 bind the measurements to
candidate e685b31e16de44c4cc3467c3261d9afab549ad6b0f6c0d7c30cf33e488862683.
Attestation: aot-open-corpus `b2b0200eef72551511e48a61c9b2343fdb62c2f9`.
