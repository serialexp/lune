# dense-loop-v1 — native trial

Gate 1 audited at `74dd8a94`. Export only **TASK.md and dense.h** after the
freeze commit. Authorized routes: Claude default, Codex default and Antigravity
`gemini-4-neon-high`; no Grok. Each gets one independent attempt and one private
revision. Failures consume attempts. Separate Claude synthesis only after both
rounds are sealed. No compiler support is implied.

## Source and scope

The unchanged public `capability/language/numeric_for_tonumber_argv.lua` and
`programs/delivery_merge_sort.lua` in `aot-open-corpus` at ded81e12 expose
entry classification and the simultaneous input/output swap. The first passes
`tonumber(arg[1])` straight to a numeric limit; the second fills four arrays,
clips partial merge runs and swaps two disjoint pairs. They are source-transfer
obligations, not this experiment's timed images. `program.mah` deliberately
combines the two general operations in a separately specified program with
runtime values. It executes the actual numeric `for`, observes index subtype,
uses an explicit source break, reads key zero and other absent keys, and
performs complete passes on disjoint arrays. The exposed error result is a
caught language error mapped to the status specified by the packet, not a
substitute for arbitrary CLI diagnostics. `n` is an unsigned request for two
8-byte arrays with explicit overflow and resource outcomes, not a limit on the
language's loop indices or a permission to reject large inputs silently.

The 72-byte records are typed ABI values, **not** an alternative grammar for
`tonumber`. No restricted decimal parser or early process exit. The bound on
body visits is in the source so that non-progressing floating loops are
observable and finite. Every final element is required, not just a digest.
For execution measurements the caller consumes the entire result by computing
`sum(j*A[j])` and emits seven decimal fields including the status. Even the
largest element is below `16*(3*65536+8)+60`; the weighted sum fits i64.
The maximum stack scratch of the reference is 524288 bytes in addition to
caller-owned output. Invalid extents cannot reach a scale, allocation or load.

## Reproducible sampling plan

`coverage.mah` order and `cases.zig` indices must agree. Each region is a
batch of 16 calls. Sweep one axis at a time **crossed** with other values:
not a claim of exhaustive Cartesian coverage. `j` below is the zero-based lane.
Use one nonzero private u32 seed for the entire cohort. SplitMix64 stream per
(mode,j), uniform draws with rejection via `ring/common.zig`. Never publish
seed, generated inputs, raw responses or private archive contents.

- 0–9 `n`: floor(65536*i/9), including zero. Cross all four pass counts,
  ascending/descending, integer steps, fractional limit n/2 and −0.5 step.
  Other sweeps default to `n` anchor `j%10`, passes `1+j%4`, ascending on
  even lanes and descending on odd lanes. Probes cycle through i64 min, −1,
  0, 1, n, n+1, i64 max and private uniform [0,n].
- 10–18: fractional induction, NaN step, empty, zero (int and −0.0),
  rejected extents immediately past both limits and u64 max, signed add
  overflow both ways, special FP starts, alternating failure/success, seeded
  mixed holdout (random valid n, passes, first/limit in ±65536, step in ±4,
  independent int/float tags, probes −32768..98304).
- 19–22 every pass count; 23–43 every tag at each of the three positions.
  44–83 ten ordered i64 ranks `min + floor((2^64-1)*i/9)` for first,
  limit, step and probe. Alternate integer and rounded floating values for
  numeric controls. 84–93 ten unsigned extent ranks `floor((2^64-1)*i/9)`.
- 94–123 ten finite binary64 ranks per control, from −max to +max over
  ordered bit patterns including both zeros. 124–128 (`edge=0..4`): special
  limits, special steps, inexact int limits against rounded double starts,
  all small vector tails 0..15 and multiple simultaneous type errors.
  Special rows include NaNs, infinities, both zeros, subnormals and ±2^63.

`judge.zig` computes expected results outside timing using `oracle.zig`:
exact f128 comparisons of widened i64/binary64 operands, binary64 additions,
checked integer adds and literal double buffering. It checks every element,
untouched suffix and sentinels, input bytes, outputs and FP controls. One
warmup then 13 timed batches per region, thread CPU ns/16, no pooling. Controls
use public seeds distinct from the private holdout. `control/entry.S` is an
independent scalar x87 comparator and backwards in-place transform. It is not
a submission. `test_dense.mah` also mutates local sources to require rejection
of wrong answers, boundary and error handling, input/guard/FP corruption,
extra exports and attempts to include a file absent from the build sandbox.
Scope: cooperative reviewed entries; canaries are not a proof of memory safety.

## Assembly and isolation audit

`reference/entry.S` is GNU assembly. It classifies once. For integer induction,
check unordered and out-of-range float limits before directional floor/ceil;
`jo` stops before an overflowing index can enter the body. For float induction
an integer limit rounded to an excluded double endpoint changes the comparison
to strict; the invalid-conversion sentinel for +2^63 is handled separately.
Negation orients descending comparisons and the sign test together. The
unordered step is descending and the unordered next index fails admission.
The output buffer is one side of a ping-pong pair; pass parity chooses its
initial role. The adjacent-read AVX2 blocks touch only complete groups of
four, followed by a scalar tail. The unsigned `(probe-1) < count` check also
excludes negative keys. No callee-saved register or FP control changes.

The callable entry goes through existing `sandbox.mah` snapshot, isolated GCC,
`nm`/`readelf`/`objdump`, static link and runtime namespaces. No judge data in
the public packet. A second isolated link uses **the same inspected object**
plus `process.S` (static, stripped, no CRT). The published open corpus `capability/host.lua`, `memory/measure.c`
and `memory/cold.c` harness runs the standalone image **inside** its namespace,
with no host execution fallback. A manually reviewed submission must match an
isolated callable score (source, packet, conditions, disassembly and sections)
before linking. The native-only replay adds the 512 MiB address-space limit
and descriptor and file limits ahead of the measurement helper. No provider
code enters a host benchmark. The adapter reads the same 16-record binary file as tier 0
and JIT and writes the complete output. The VM includes source loading and
compilation, the assembly includes startup/IO, not offline assembly time.

Each engine runs once untimed, then three rotations on logical CPU 3.
Native-only replays retain the same three cold/warm repetitions but omit
VM launches; compare with the frozen VM rows. These fresh-process results
are not back-to-back callable pairs. For
each engine verify cold pages on dedicated file copies (executable, input,
and VM source where applicable) with fsync, fadvise and mincore, then run a
fresh warm process. Failure aborts; never clear global caches. Validate every
output and exit, including the separate `strace -c` run. Report wait4 user +
system CPU in ns (microsecond resolution), median and max−min per phase,
maximum ru_maxrss in bytes across six runs, actual ELF bytes, completed calls
including execve but not nonreturning exit. No wall or timing assertions in
unit tests. `report.mah` rejects missing rows or any warm/cold JIT loss. These
are native-reference measurements, not `candidate.tsv` or compiler evidence.

## Local reproduction

Use a dedicated ReleaseFast host VM `V`, private directory `D` on the project
disk, pinned Zig and the adjacent open corpus. The default tool cache may have
stale entries; the measured build used `ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local`.

```
just trial-test aot-source-test
V aot/blind/dense-loop-v1/process.mah D V 3 [existing-private-seed-file]
V aot/blind/dense-loop-v1/report.mah D/local.XXXXXXXX fresh-report.tsv
# After manual review and isolated trial-score, native-only replay:
V aot/blind/dense-loop-v1/process.mah D V 3 seed-file entry-path score-1.json
V aot/blind/dense-loop-v1/report.mah D/local.XXXXXXXX fresh-native.tsv native
```

The archived `callable.json` has disassembly, section and packet/object hashes,
raw batches and spreads. `samples.tsv` holds rotated process data; `seed` stays
private. Use the same seed file for replay. See [region results](regions.tsv) for the measurements.
## Audit run — 2026-12-28, baseline 38abd5ab

Unchanged open inputs verified in the published sandbox against tier 0 and
native JIT: `numeric_for_tonumber_argv.lua` 0→0, 7→28, 123.75→7626, −1→0,
`bogus` → exit 1, `'for' limit must be a number` on line 3. Merge 0→0,
13→48302, 123.75→628098. No changes to these sources.

The current, formatted source and archived process copies agree. Authoritative
private directory: `../dense-loop-v1-trial-runs/local.j1gIznE5/`. Do not use
`local.EUBnPgbT` (prior to formatting the measured program and adding run
metadata). The public-seed scalar control and AVX2 reference at 4294967295
measured 142957 vs 60627 ns/call at n=65536 and 65634 vs 24615 at four passes;
they are controls, not entrants. The private run in regions.tsv is separate.

| 16-call process | Assembly warm / cold ms | JIT warm / cold ms | Tier 0 warm / cold ms |
|---|---:|---:|---:|
| n=65536 | 1.301 / 1.434 | 59.120 / 61.348 | 76.307 / 76.502 |
| mixed holdout | 0.429 / 0.437 | 9.633 / 14.067 | 9.998 / 12.659 |
| recovery | 0.472 / 0.612 | 30.355 / 32.117 | 23.461 / 24.301 |
| NaN step | 0.096 / 0.128 | 0.965 / 2.709 | 0.698 / 1.983 |

129 regions, 2,064 records, 258 phase comparisons, zero assembly losses to
native JIT. At n=65536, peak RSS in bytes and completed calls: assembly
983040 / 4, JIT 14712832 / 170, tier 0 12042240 / 130. Assembly ELF 2072
bytes; actual ReleaseFast VM ELF 40637088 bytes (not stripped to match the
assembly); source and input are not ELF bytes. The small process cases include
VM startup and binary decoding; ratios are not loop-only speedups.

SHA-256 identities (same host, AMD Ryzen 9 9900X, GCC 13.3.0, Zig 0.17.0):

```
0b82b227878efd27aed94d354a6dd090358400328ffdcbf7d1e9d0a14014ae8d  host ReleaseFast VM
8d00032f7df6c9cfaa80d9efe0e369b3ae0167395555e8f8b5207e67c5f15309  standalone ELF
fef6613ecd07490f3a90c8f9155c3653e9b7eb0889ccc4bddb477415389ddf25  judge object
d8aa62d07ad0b8502ac59c72d00517ddae25cd93da354cc53a9cf272a1e8ab6f  private samples.tsv
f03e8f9df3cbca2ff662c54825b557d6fc5931fbfa667f3d586c8231bbf43a5b  private callable.json
34cec0e9b313b939a8e31ad1f21012553b80d88e7228a5cfd91f997cbe57ed7d  regions.tsv
```

`../dense-loop-v1-trial-runs/audit-preview/` contains an **uncommitted**
three-row `freeze.tsv` prefix, `TASK.md`, `dense.h`, `entry.S` and `regions.tsv`.
It is not a seal. Gate 1 audit must precede the actual record commit. No
pre-existing standalone compiler operation is certified by these measurements.
