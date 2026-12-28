# CLI number v1 — frozen native trial, no compiler admission

Only TASK.md and number.h form the public question. Gate 1 audited at
56828702, freeze 54f2e259. All seven requests consumed; no retries. See
[the bounds and matched controls](../../trials/records/cli-number-v1/bounds.md).
The historical number-v1 packet is separate. Stop before Gate 5.

## Why the VM pin differs

`print(tonumber(arg[1]))` with `0x1.00000000000008001p0` is strictly above
the midpoint after 1. The 4c6c8381 VM and JIT returned 1, but Lua 5.4 and
previous Safe returned 1.0000000000000002. The pinned Zig hexadecimal parser
cuts long mantissas using a decimal threshold. VM correction f866d193 keeps
15 significant nibbles and a sticky bit and rounds once at the final spacing.
5,000 generated `%a` comparisons matched Lua 5.4, including subnormals.
`process.mah` checks the ReleaseFast VM revision and SHA-256 and the immediate
previous sealed Safe compiler from cli-print-v2 (574019fe). For all 56 final
inputs, the 4c6c8381 Safe and 574019fe Safe controls agreed: 53 exact outputs
and three UnsupportedOperation (call) refusals. Refused is not a timing or a
pass. Only the exact clean method of refusal is accepted.

## What is measured

`cases.zig` is shared by the callable judge and the trusted execve launcher.
Zero-based modes, matching `workloads.mah`:

- 0–9: single arguments, floor(i × 131071 / 9) bytes, empty or zero-padded 7.
- 10–13: 1–4 arguments; integer, hex sticky tails, explicit base, mixed.
- 14–22: 256 parses per family: integers, overflow, hex integers and floats,
  scientific, subnormals, midpoints, invalid and whitespace. 23 crosses all
  35 bases with case, overflow, sign, prefix and invalid examples. 24–25 are
  private seeded mixtures and invalid/valid recovery streams.
- 26–35: 1 + floor(i × 255 / 9) seeded mixed arguments. 36–45: 256 seeded
  fractions of 1 + floor(i × 899 / 9) digits. 46–55: 256 signed decimal and
  hexadecimal forms at -1100 + floor(i × 2200 / 9). No pooling.

Tag and all payload bits checked against `src/numeral.zig`, including nil.
Preflight includes null empty input, both guard pages, 65 alignments, every
byte in every base, page-ending decimal suffixes, 131071-byte midpoint tails
and maximum-length base wraps. One warmup then 13 thread CPU samples per
batch; result checking, FP controls and mutation checks outside the timer.
Manual ABI, instruction, bounds and effects audit remains necessary for entries.
The scalar integer path reads only within the trimmed span. Binary conversion
uses two 48-limb stack integers. For long decimals the first 19 significant
digits give a lower endpoint within 1/32 half-ULP; retry with 800 digits when
the remaining interval could cross the midpoint. Binary64 midpoints have at
most 768 significant decimal digits. A 16-byte suffix read requires at least
16 remaining bytes. Hex keeps 16 nibbles and sticky; excluded digits cannot
reach the guard bit. Constant scratch, linear scan, no allocation or syscalls.

Only the trusted judge exports a vector of bases to `scripts.mah`. Each actual
script consists of `print(tonumber(arg[i]))` or its explicit-base variant.
No values or answers in the linked descriptor. `caller.S` validates argv via
the startup reference, computes lengths, calls the entry once per argument and
renders tagged events through the print reference. The two tiny preprocessor
wrappers rename their unused Linux entry points. Their cost is included.
Three rotated cold/warm wait4 CPU pairs per engine on CPU 3 inside Bubblewrap,
verified file eviction before cold launches, maximum RSS in bytes, stripped
ELF bytes, separate strace -c totals (execve included, nonreturning exit not
counted). Affinity is not isolation. Never execute submitted code on the host.

## Reproduce from the project root

```text
ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local just trial-tools trial-judge-test
ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local just aot-source-test fmt-check
zig fmt --check build.zig src/numeral.zig aot/blind/cli-number-v1
./zig-out/bin/mahina aot/blind/test_providers.mah
taskset -c 3 ./zig-out/bin/mahina aot/blind/test_cli_number.mah
./zig-out/bin/mahina aot/blind/cli-number-v1/process.mah ../cli-number-v1-trial-runs ../cli-number-v1-trial-runs/gate1-vm 3 <private-seed-file>
./zig-out/bin/mahina aot/blind/cli-number-v1/report.mah <new-run> <new-run>/regions.tsv
```

Omit the seed file for a fresh draw. For audited native replay only, append
the source path and its score-1.json to the process command after the seed
file, then append `native` to the report command. Only the trusted reference
supplies base descriptors. Private archive `../cli-number-v1-trial-runs/`:
initial local.jXLchMz8 matched but lost nine JIT comparisons at 400–900
fractional digits. Building all 800 digits cost 2,745,212 ns/batch at 900.
The bounded first pass reduced this to 108,013 ns in local.oq7r0DCl. Final
local.Bl1E00fB includes the widened base-wrap crossing, guard preflight and
explicit unsigned argument zero extension. Same seed; 118,812 ns at 900.

56/56 matched VM and JIT, zero warm/cold JIT median losses. Safe refused
small-base, all-bases and mixed-holdout; previous faster/tied/slower than the
control in 31/1/21 warm and 17/1/35 cold regions. Not a universal improvement.
Parser object 1,601 B text + 216 B rodata. Complete stripped ELF 14,680–14,928 B
(3,626 B text, 10,408–10,656 B rodata). Small integer: 100/142 µs warm/cold
vs JIT 435/1181 µs, 196608 B peak, three syscalls. 900 digits × 256:
646/684 µs vs JIT 1692/2641 µs, 679936 B peak, four syscalls. Private raw
samples and the external audit-preview/ retain individual region results.
