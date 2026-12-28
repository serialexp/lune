# CLI startup — source transfer and compiler cost

## Rule and proof boundary

Run strict argument validation **before the first user effect**, including
when there are no effects. A validated top-level bytecode stream consisting
only of `ret` with zero results and no subprototypes or upvalues needs no
script body or value representation. This is an effect proof, not a source
text or filename match. Keep the normal source size and NUL checks, parser,
compiler, diagnostics and census before this dispatch. Calls, return values,
`ret_close`, extra instructions and every unproved stream continue through
the old compiler. In particular a dead read does not prove a valid argument.
No admission of any old operation, leaf, print path or JIT change here.

`cli_startup.emitArgvUtf8Prelude` accepts the initial Linux stack, preserves
RSP and nonvolatile registers on success, and falls through into the next
emitter. Empty scripts then exit 0. Only the OS shim knows stack layout and
Linux write/exit syscall numbers. SysV `validate_argv` takes an explicit
count, pointer array and callback; non-Linux callers would have to supply
that ABI and normalize their write results. No embedded binary or libc.

- `argc <= 1` permits immediate success, even with a null array. Otherwise
  count down exactly the script pointers, never reading argv[0] or requiring
  a sentinel. The signed byte test `< 1` stops on zero and high bytes; carry
  distinguishes zero. Testing a later byte is valid only after the preceding
  byte is nonzero. The final unrolled test advances the pointer arithmetically
  but dereferences only its previous byte. A mapped page is not a span proof.
- The nine residual languages in bounds.md are represented by control flow:
  ready, one/two/three ordinary continuations pending, E0/ED/F0/F4 constrained
  first continuations, and failure. E0 needs A0..BF, ED 80..9F, F0 90..BF,
  F4 80..8F. Signed `< −64` accepts precisely 80..BF. Same-width backedges
  require the **next** lead within C2..DF, E0..EF or F0..F4 and repeat the
  restrictions. NUL while pending fails; no scalar spans two arguments.
- Failure stops the scan. Three saves align the callback and preserve its
  address, the unconsumed diagnostic pointer and remaining count. EINTR (−4)
  retries unchanged; short writes advance only by accepted bytes. Zero or
  other negative results exit 2; delivery of 56 bytes to fd 2 exits 1. No
  stdout or fallthrough. Normal Linux signal disposition is not changed.

## Pricing and reproducibility

Use the compact scalar strategy of Codex R2 (`4e91d831`), not the exact
object layout. Its ELF was 1160 B vs synthesis 2704 B and Claude R2 4616 B.
The independent valid-holdout process medians were 81/122 vs 151/206 µs
for synthesis. This is **not** a general ASCII speed win: synthesis beat
Codex R2 by 1298 ns on 32 KiB in their paired block. The width-only swap
also split on both holdouts. Favor small startup cost, strict boundaries and
no tables; do not infer a universal throughput ranking from isolated runs.

Private archive `/home/bart/Projects/cli-startup-v1-trial-runs/`. The primary
is ReleaseSafe, peer ReleaseFast. ELF SHA-256
`631293541333536b6fbf209d84965dfdede1abd0640273d447ec244137dab066`,
988 B (176 B ELF header area, 800 B prelude including diagnostic and Linux
glue, 12 B success exit). `transfer-regions.tsv` is the same ELF replayed
on all 64 frozen raw argv regions (`gate6.2JC6ROMv`, three cold/warm pairs,
strace separately). Zero status/stdout/stderr mismatches and no median JIT
losses against the frozen JIT table. Malformed inputs reached the process via
execve, not Unicode conversion. Sink fault modes use ordinary stderr here;
unit tests exercise fault returns, protected page ends and null arguments.

## Gate 6: same output

No executable cache or reuse. Budget: constant validation-emitter work and
scratch independent of source size and runtime argc, linear frontend work
bounded by the existing 1 MiB source limit. Runtime scan is linear in bytes
and pointers visited, with constant stack and no heap, blocking writes only
on failure. Retries have no finite bound under arbitrary EINTR.

First Safe compiler `profile0/aot-compile` SHA-256
`b5777b9fcfbd0e0145847c92ffa04a44b2fbaa2251f97687a3bed79e4a702bba`.
First fresh-process measurements including source read and publication:
empty 693 µs / 1300 KiB; 1 MiB comment 1968 µs / 2452 KiB. At the cap a
late syntax error rejected in 2007 µs / 2452 KiB; one byte over rejected in
1090 µs / 2484 KiB, neither published. No source shortcut.

`gate6-perf.mah`, 160 fresh compiles of each endpoint, CPU 3, perf cycles:u
period 100003, `profile0/perf.data`. Of 5680 compiler-image samples mapped
with addr2line including inline frames, 4033 in `Lexer.skipComment` and only
17 in cli_startup. The dominant work is outside this transfer; do not bypass
it. Within the emitter, reserve code, labels and fixups once instead of
repeated arena growth. Prediction: at most four allocations including a
copying ownership transfer and lower allocated bytes on a no-remap allocator;
reject if image or proof changes. Not a prediction of a visible end-to-end
speedup. The CLI publishes a static PIE rather than mapping callable memory;
execution and cold file-backed pages are measured separately.

## Future JIT use

Argument scalar validity is a host-entry fact only after validation and only
for the same immutable bytes. A mutable arg table or a host-injected value
requires provenance and type guards or ordinary fallback before consuming
it. Never replay a diagnostic already written on a deopt. A pure empty body
has no hot loop to tier; emitting a second validator in a trace would repeat
work without evidence of benefit. No JIT performance claim.
`profile.20dv68mS`, 12 alternating AB/BA pairs per endpoint on CPU 3,
wait4 CPU µs and peak RSS KiB per fresh compilation (median; range = max−min):

| source | before µs (range) | after µs (range) | paired Δ AB / BA µs | before → after KiB |
|---|---:|---:|---:|---:|
| empty |353 (146)|357.5 (215)|+16.5 / −5|1288 → 1276|
| 1 MiB comment |1614 (1432)|1489.5 (784)|−136 / −9.5|2440 → 2428|

All 48 ELFs matched the saved baseline byte for byte. Both rejection cases
still refused with identical categories on the saved Safe, new Safe and Fast
compilers. Retain the reservation for bounded allocation work; both endpoints
used 12 KiB less peak RSS (zero within-arm spread). Empty reversed order,
and the long input's spread exceeded the change, so no general timing claim.
The unmodified lexer dominates the long source. A different frontend or a
cached encoding would require separate evidence.

## Whole-process protocol

`fixtures.mah` and `gate5-score.mah` in the private archive. Five public rows:
no script args, 32768 ASCII bytes, 1024 repeats of é中🌙, 256 mixed strings
including empties (all on empty source), and a 1 MiB line comment with one
argument. Two pre-existing sources outside the startup packet: the empty
fixture in `aot/whole/test.mah:388` with one empty argument, and the exact
`-- only a comment` plus LF from `src/format.zig:1408` with three arguments.
The sources predate this implementation; these runs are not blind. Neither
is evidence of transfer beyond effect-free programs. Independent unseen
scoring by @stormy-wolf matched all seven timed and 35 boundary/error checks.
Five samples per private timing; no tier-zero or JIT regressions. Eleven
previous-only increases are retained in the seal with their measured spreads.
The private compile increase of 117 µs and cold increase of 42 µs exceed
their candidate spreads; neither exceeds the previous spread. No assumption
about private input shape or causal attribution.

Both build modes compared at identical source paths (`preflight.je9MI5Ui`),
all seven matched the above ELF and tier zero. Nine prior image pins matched.
Baseline `4c6c8381` Safe and VM, `--jit-native` implies trace. Nine rotated
cold/warm pairs and nine alternating fresh compiler processes per AOT engine,
CPU 3. wait4 user+system converted to ns, median peak RSS × 1024, stat file
size, separate strace -c, max−min spreads. cold.c verifies eviction of each
executable and each nonempty VM source; empty files have no pages. No separate
handwritten reference for these source-suite rows. The native trial and raw
argv transfer replay above are separate comparisons.
`score5.0K9iaxfx`, load averages 37.17 / 37.44 / 55.24 before scoring.
All rows: 196608 B peak, 988 vs 2094 B previous; one vs three traced calls
(execve included, exit omitted). No output-only runtime, ioctl or signal-mask
setup on this path. Compiler RSS median 1245184 B empty to 2424832 B at
1 MiB, zero within-case spread. Times below are µs (full ns and spreads in
the TSVs); no candidate warm or cold median above JIT.

| program | warm/cold | previous | JIT | compile / previous |
|---|---:|---:|---:|---:|
| no_args |172/242|168/254|675/1788|480/510|
| long_ascii |184/273|184/295|668/1730|525/569|
| multibyte |154/232|171/231|713/1707|573/622|
| many_args |172/241|182/262|720/1735|579/532|
| reader_limit |102/119|99/125|1391/2431|1192/1180|
| empty |202/243|148/234|692/1795|519/533|
| format_comment |126/174|115/180|473/1350|433/436|

Eight strict regressions against previous, all retained. Warm no_args +4,
reader_limit +3, empty +54 and format_comment +11; cold multibyte +1 and
empty +9. Each is smaller than both arms' corresponding spreads. The new
counted scan and callback path are not instruction-identical to the old leaf;
the image and syscall savings do not guarantee a lower process median.
Compile many_args +47 and reader_limit +12: argv is not compiler input;
assembler and fixups replace appending a binary leaf, with the same parser.
Both increases are below both spreads. No attribution to runtime argc or
claim that this compiler always wins. Retain the explicit fault semantics,
smaller image and lower syscall count.

Shared `gate5-shared` → `gate5-recheck`: unchanged witness compiler hash,
no changed alternatives, counters or images. Not a before/after test of the
separate whole-script driver. Runtime ratios above 1.10 were inconclusive:
ring t=1 1.179, t=1821 1.107, n~t 1.314, n=111111 1.190, n=444444 1.146,
n=666666 1.317; rank n=1000000 1.253 and square 1.123. Every range spans
1 on byte-identical controls. No compile median ratio above 1.10.
