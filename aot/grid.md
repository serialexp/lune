# From packed grid instructions back to a callable

[Native experiment](bounds/pi/README.md) → [arithmetic effects](grid.zig) →
[direct emission](grid_native.zig) → [source derivation](source_grid.zig).

```
just aot-grid bench/pi_leibniz.lua leibniz 50000000 5000000 .zig-cache/fresh-grid.bin
just aot-grid-bench bench/pi_leibniz.lua leibniz 50000000 5000000 3
```

The first command takes source, declaration name, certificate limit, actual
unsigned input and a fresh image path. It returns binary64 bits, **not** the
printed output of a whole program. The argument denotes a declaration, not a
lookup in an environment that could have rebound it. The real parser and
bytecode compiler validate the chunk. Neither host calls nor argument parsing
are executed. Only a closed, synchronous, single-argument local function is
specialized. Renaming, regrouping locals, swapping commutative operands and
changing constants do not select a different backend. No name or source hash
participates in legality. This is one explicit lowering, not a ranked choice.

## What the instructions require

| Operation | Proof | Counterexample and recovery |
|---|---|---|
| Erase the source loop and locals | One assignment per state cell, symbolic reads in source order, no calls, captures or visible stores. Return observes only the sum with optional positive scale. | Printing a partial sum or flipping before the read: reject before emission. |
| Shift/mask trip count | Index starts at zero, advances by one, strict `<` against the parameter. A checked u32 argument bounds all updates. | Fractional or negative arguments cannot use this ABI. A future caller must guard before converting and resume at entry. |
| Signed packed denominators | Positive integral affine coefficients, endpoint fits signed 32 bits. All intermediate integers are exact in binary64. Four lanes alternate signs, 32 terms preserve phase. | A varying amplitude, fractional stride or unsafe endpoint rejects; do not substitute reciprocal multiplication. |
| Prefix, translation and `vpaddq` | After two terms, derive the positive normal exponent and midpoint bias. Check each subsequent ordered sum and biased term stay in that binade. Differences of bits then count grid units. Modular accumulation and bias removal preserve the final bits. | Changing intercept from 1 to 3 at stride 2 crosses a boundary. Reject rather than translating across unequal spacings. |
| Deferred correction | At each unequal increment require ±1 and the adjacent bias to give the ordered increment. Emit signed deltas and indices, never partial answers. Apply only indices strictly below the packed endpoint. | At k=6 the ordinary even translation is one unit low. Reject on any unproved discrepancy or more than 256 corrections. |
| Tail and return | The prefix plus packed count is even; resume with positive numerator. Short calls start at zero. Scalar division and addition retain separate rounding. | Reject a changed MXCSR control state or input beyond the certificate before entering native code. Sticky flags are outside the ABI. |

`Kernel.run` is the checked boundary; the raw image alone does not guard its
caller. Compilation and execution require Linux x86-64 AVX2. The injected
allocator owns assembler scratch; executable pages use the registered W^X
mapping. The compiler never reads the witness, links a submission or runs an
external assembler. Only `just aot-source-test` builds the independent GAS/ld
oracle, with aligned data at offset 448, then compares all 1,152 bytes. At
50M the image SHA-256 is `40d806b7225848ebf251a1588454d0d54f0b2fd487b12e1813d948b17572a488`.

## Compilation budget

Prediction before measurement: the bounded proof scan dominates at large
limits. It is one pass, O(limit) time and fixed scratch (256 events, no
per-term allocation); the offline driver refuses limits over 50M. On the
9900X, CPU 3, Safe build, 11 source-in-memory to registered-code compilations
per row, monotonic ms excluding execution and destruction:

| Certified limit and input | Corrections | Min | Median | Max |
|---:|---:|---:|---:|---:|
| 50k | 22 | .109 | .119 | .417 |
| 5M | 36 | 8.517 | 8.729 | 12.369 |
| 50M | 46 | 82.238 | 83.065 | 86.537 |

At 5M the measured native bodies cost about 0.20 versus 0.40 ns/term for
packed grid versus ordered AVX. That difference is about 1 ms per call.
Against an already available ordered body, roughly nine calls are needed to
recover the 5M compilation, or 84 for the 50M certificate at the same input.
These are planning estimates from separate runs, not matched JIT timings.
There is no profiling, invalidation or recompilation in this driver. A JIT
would additionally owe dispatch, guards, exits, retries and any profiling;
the scan does not pay for a single such call. Next [reduce time to this same image](README.md#time-to-the-same-code)
from the `334fe17b` AOT baseline. Record which proof steps fit tighter budgets
and what a JIT could reuse. Online parity checks with replay would change the
kernel; price them against ordered accumulation separately afterwards.

## Gate 6 — cold compilation profile

```sh
just aot-profile .zig-cache/fresh-profile 3
# After changing the compiler, supply a saved executable from the first build:
just aot-profile .zig-cache/fresh-pairs 3 .zig-cache/profile-leibniz-v1/baseline
```

Use a fresh directory each time. In this checkout set
`ZIG_LOCAL_CACHE_DIR=.zig-cache/gate-direct` if the default build cache is
missing `embed_assets`. Save `.zig-cache/aot-compile` before changing it. Both
arms must support `grid-sample`. The optional fourth argument selects a grid
fixture module under `aot/cost/` (default `leibniz`). The [fixture](cost/leibniz.mah)
pins source, result bits and full image hashes from the uninstrumented compiler;
none of these are compiler inputs. The [Mahina runner](cost/profile.mah) checks
every sample, saves images and `samples.txt`, and publishes `summary.txt` last.
Only use completed directories. With a baseline it alternates AB/BA for twelve
pairs per size and reports the median of paired current/baseline ratios.

Each sample starts a fresh Safe compiler process pinned to CPU 3. Monotonic
elapsed time begins with source in memory. Derivation includes parsing and
validation; proof includes target checks; emission includes fixups; mapping
includes registration and assembler cleanup. One checked native call follows
on its own clock. Process startup, image I/O and hashing are excluded. The
tracking allocator counts compiler heap requests, not stack or executable
pages. No sampling inside the proof loop. Space is bounded by the source cap,
256 corrections, and twelve images per size per arm; the original scalar proof checks
`limit - 2` terms after the prefix.

Prediction: certification dominates at 5M and 50M. First instrumented baseline
(`.zig-cache/profile-leibniz-v1`, 12 fresh processes per row), milliseconds:

| Terms | Compile median [min, max] | Derive | Prove | Emit | Map | Run |
|---:|---:|---:|---:|---:|---:|---:|
| 50k | .335 [.235, 1.322] | .230 | .085 | .014 | .010 | .010 |
| 5M | 7.202 [6.021, 9.030] | .207 | 6.955 | .029 | .023 | .985 |
| 50M | 78.893 [70.030, 83.651] | .228 | 78.563 | .032 | .038 | 9.861 |

Stage medians are independent. All 36 images and answers matched; each compile
made 55 allocations and peaked at 24,337 tracked bytes. This is a new baseline,
not a speedup over the earlier in-process measurements. At 50k derivation is
largest. At 50M even free emission would leave nearly the entire cost intact.

**Potential JIT use:** a known bounded trip count and proven alternating fold
could allow reuse of a certificate across calls. Entry still needs range and
floating-point control checks; failure before any effects permits the original
loop. There is no optional plan search to skip. The original scalar proof costs more
than a single execution at every measured size; observation cannot replace
it. Certificate lifetime, invalidation and reuse frequency remain unknown.

## Proof-stage competition

[Grid proof v1](blind/proof/synthesis.md) measured a parity-only, guarded
reciprocal approach at 8.041 ms for 50M in the isolated ReleaseFast judge.
This is not a replacement for the cold Safe baseline above. The application
for a future JIT is a smaller potential certificate cost, not permission to
skip the proof. Linear worst-case work and exact replay remain budget risks.

## Compiler transfer

[A: literal, B: exact parity, C: certified filter](grid-proof.md). The normal
compiler uses C with B replay and A fallback. The judge retains A. Prediction
before transfer: B beats A at 5M and 50M; C improves on B at 50M but has no
advantage at 50k. No added heap allocation; cap scratch independently of n.

```sh
export ZIG_LOCAL_CACHE_DIR=.zig-cache/gate-direct
base=.zig-cache/profile-leibniz-v1/baseline
just aot-profile .zig-cache/fresh-ab 3 "$base" leibniz exact
just aot-profile .zig-cache/fresh-ac 3 "$base" leibniz filtered
just aot-profile .zig-cache/fresh-bc 3 '' leibniz compare
```

`compare` uses the same binary in both arms. In each report A/B mean left/right
in that comparison, not global strategy names. To recreate the pre-transfer
baseline use the instrumented driver from `b8b6251f` built separately. Without a
saved compiler, use `scalar`, `exact` or `filtered` for single-arm diagnostics.

### Results (2026-12-25)

Ryzen 9900X, CPU 3, Safe, 12 alternating fresh-process pairs per cell.
Cold compile medians in **ms**; ratios are medians of paired times [min,max],
not ratios of separately computed medians. Each row is a distinct block.

| Terms | Comparison | Left → right ms | Right / left |
|---:|---|---:|---:|
| 50k | A → B | .326 → .193 | .635 [.377,1.278] |
| 50k | A → C | .297 → .215 | .715 [.075,1.854] |
| 50k | B → C | .230 → .229 | .931 [.685,1.494] |
| 5M | A → B | 8.257 → 1.297 | .169 [.138,.232] |
| 5M | A → C | 9.734 → .966 | .100 [.094,.116] |
| 5M | B → C | 1.296 → .994 | .764 [.677,.825] |
| 50M | A → B | 95.115 → 11.014 | .116 [.114,.143] |
| 50M | A → C | 94.378 → 7.121 | .0756 [.0726,.0768] |
| 50M | B → C | 10.991 → 7.175 | .646 [.633,.706] |

C replayed 170,496 of 4,868,928 attempted terms at 5M (3.50%), and
643,584 of 49,868,928 at 50M (1.29%). At 50k it used only B; no filter
win claimed. The B → C comparison measures the whole filter including lane
layout and replay, not the separate contribution of each instruction.
Keep C: it reduced compile time in every B → C pair at both large limits.
The 50M proof itself fell from 94.126 to 6.895 ms in the A → C block.

All 216 images and result bits matched. Same 55 allocations and 24,337 peak
tracked bytes; the 50M image still has 46 corrections. In A → C the checked
native call medians for C were .0099, .985 and 9.940 ms; paired runtime
ratios 1.000, 1.001 and 1.012. No runtime speedup claimed. For a 50M limit
with stride 2 and intercept 3, all strategies reject on the first post-prefix
term. Tests also cover a valid fold requiring scalar fallback and rejection
within a tie block when the event buffer is full.

### Budget implications

At 5M, C's median fits a 1 ms **planning** budget but its observed maximum
exceeds it. At 50M even C is several milliseconds. Under tight latency limits
bound work up front, reuse a certificate only under unchanged fold facts and
within its range, or decline the specialization. The filter can replay every
block and the scalar path can still be linear. A future JIT would owe entry
and floating-point checks, invalidation, recovery and discovery costs. No JIT
simulation, installation or one-call profitability inference. Further work
at the large limit should target the remaining linear scan, not emission.
