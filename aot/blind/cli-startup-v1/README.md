# CLI startup v1 — local Gate 1 only

Only `TASK.md` and `startup.h` form the proposed packet. No invitations,
freeze or admission. `cli-print-v2` stopped before transfer because the
existing whole-script test (`aot/whole/test.mah`, invalid unused final
argument via xargs) requires validation **before any output**, even if the
source ignores its arguments. The old startup uses an untrialed UTF-8 leaf.
Use the unchanged empty script (zero bytes) to isolate that requirement.

## Sampling and isolation

`cases.zig` owns the zero-based order matching `workloads.mah`:

- 0–9: one ASCII argument, floor(i × 32768 / 9) bytes, including empty.
- 10: no script arguments. 11–14: 1024 runs of two-, three-, four-byte
  scalar boundary sequences or mixed ASCII/UTF-8, including noncharacters.
- 15–34: both lone continuation endpoints, overlong forms, surrogate
  endpoints, above-max, F5 and FF, every nonempty truncated prefix length
  and wrong final continuations. 35–38: malformed FF with a five-byte
  short sink, repeated EINTR interleaved with short writes, or a partial
  write followed by zero or negative failure. Faults are callable-only;
  real processes use the same malformed argument with ordinary stderr.
- 39–40: private seeded 64-argument mixtures, valid or a malformed sequence
  in argument 52. 41–43: invalid middle, truncation split across two
  arguments, and 256 empty strings. 44–53: ten 1..256 argument anchors
  cycling valid widths. 54–63: 255 valid arguments then a 32768-byte
  final argument with FF at ten positions from 0 to 32767 inclusive.

The Zig judge compares against strict `std.unicode.utf8ValidateSlice`, tests
null argv for argc 0 and 1, invalid argv[0], every nonzero lead crossed with
ten second-byte boundaries, and 128 additional seeded cases. Guard pages
follow the last pointer and NUL at 65 byte alignments, and stand in for the
ignored pointer and the string after an invalid argument. They belong only
to the trusted judge. Count exact diagnostic bytes, fd, return value and
sink calls; check FP controls, argument memory and pointer immutability.
One untimed warmup then 13 thread-CPU samples per complete validation,
including checked callback work and timer overhead. No subtraction or pooling.
Manual source and disassembly review is still required for register ABI,
no syscall in the callable, absence of undefined behavior and v3 compliance.

`launch.zig` passes raw bytes by execve inside the existing Bubblewrap
sandbox, **before** wait4 or strace starts. No shell, encoding round trip,
xargs status translation or seed argument reaches the measured executable.
Same generated script arguments for all engines. A zero-byte script has no
file pages; `cold.c` verifies eviction on the executable only. Three rotated
cold/warm process pairs per engine, peak RSS × 1024, stripped file bytes via
stat and separate strace -c totals (includes execve, omits nonreturning exit).
No measurement is taken from provider code here. The process runner is for
the local control only. Baseline checksums and revision are verified before
compiling the empty script with the archived Safe compiler.

## Reproduce

```text
ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local zig build trial-tools trial-judge-test -Dcpu=x86_64_v3 --prefix .zig-cache
ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local just aot-source-test
./zig-out/bin/mahina aot/blind/test_providers.mah
taskset -c 3 ./zig-out/bin/mahina aot/blind/test_cli_startup.mah
./zig-out/bin/mahina aot/blind/cli-startup-v1/process.mah ../cli-startup-v1-trial-runs ../dense-loop-v1-trial-runs/gate5-baseline 3 <private-seed-file>
./zig-out/bin/mahina aot/blind/cli-startup-v1/report.mah <new-run> <new-run>/regions.tsv
```

Omit the seed file for a new draw. The focused test rejects bad scalar
bounds, retry and failure handling, wrong fd, FP corruption, input mutation,
page overread, oversized sections, mutable storage and an isolation probe.

## Local control

CPU 3, host load average 26.32 before the final pass; affinity is not
isolation. `4c6c8381` VM, native JIT and previous Safe AOT. The compact
assembly scans bytes in one pass with lead-specific continuation bounds,
never assumes a readable suffix, and has a separate Linux write shim.
272 B code, 56 B rodata, 960 B stripped ELF, 196608 B peak on both holdouts.
64/64 exact stdout, stderr and status; zero warm or cold JIT median losses.
Previous AOT faster/tied/slower in 23/0/41 warm and 27/2/35 cold regions.
These are control measurements, not a global win or proof of optimality.

| Region | Callable ns | Assembly warm/cold µs | JIT warm/cold µs | Previous warm/cold µs |
|---|---:|---:|---:|---:|
| No args |131|134/219|591/1659|129/190|
| ASCII 32768 |9057|137/162|566/1605|174/193|
| Valid holdout |3707|116/157|401/1117|113/166|
| Invalid holdout |2996|166/182|704/1458|114/171|

The unsealed external preview contains all per-region measurements including
spreads. Private raw run `../cli-startup-v1-trial-runs/local.6O5CF7ju/`
supersedes `local.hAcYnDu8` after adding guarded preflight. Same seed and
identical standalone control; the earlier run also had zero JIT losses.
