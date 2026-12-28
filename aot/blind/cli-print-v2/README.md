# CLI print v2 — native trial

Supersedes unsealed `cli-print-v1` solely to correct the freestanding GCC
profile. No v1 attempt is reset, repaired or counted toward v2. The v1 first
round had no accepted entries and therefore cannot meet the record checker’s
`nothing to synthesize` condition. The one accepted revision is not a cohort.
No synthesis or admission followed. Do not change the historical packet.

Ubuntu GCC 13.3 can insert stack checks and recognize loops as libc calls
under the old hosted defaults. A stack buffer or ordinary zero/copy loop then
imports functions not present in the no-CRT ABI. This version explicitly adds
`-fno-stack-protector -fno-tree-loop-distribute-patterns` to the existing
flags. It does **not** disable builtins or relax the undefined-symbol check.
`test_cli_print_v2.mah` checks isolated object inspection and standalone link
on a C fixture, then checks the v1 flags in the same VM. Future no-CRT
`cli-number-v1` and `int-arith-v1` cohorts should declare and opt into
`freestanding_flags = true` in their initial packets.

Only `TASK.md` and `print.h` are public. Gate 1 audited at `f9f61d07`. The unchanged
header digest, operator assembly, Zig judge, cases, descriptor materializer,
limits and [73-region sampling plan](../cli-print-v1/README.md) are inherited.
The versioned process and report scripts retain v1’s measurement protocol but
select v2 metadata, reference path and comparator. The report refuses v1 data.
The mixed and binary64 holdouts use a fresh private seed. The 1 MiB span and
65536-event cases remain callable correctness checks, not process timings.

## Local replay

```text
ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local just trial-test aot-source-test
./zig-out/bin/mahina aot/blind/cli-print-v2/process.mah ../cli-print-v2-trial-runs ../dense-loop-v1-trial-runs/gate5-baseline 3 <private-seed-file>
./zig-out/bin/mahina aot/blind/cli-print-v2/report.mah <new-run-directory> <new-run-directory>/regions.tsv
```

Omit the seed file for a new draw. The operator reference at
`../cli-print-v1/reference/entry.S` uses 1520 bytes of code and 10096 bytes
of read-only data. CPU 3 local run against the `4c6c8381` ReleaseFast VM and
compiler: all 73 regions matched tier zero, no warm or cold median JIT losses.
Previous AOT was faster in 21 warm and 6 cold regions, with one warm tie.
Mixed holdout: assembly 163/286 µs warm/cold CPU, 196608 bytes peak RSS,
19952-byte stripped ELF, four syscalls, 6823 ns per callable stream. JIT
847/1939 µs, 2596864 bytes, 40637088-byte CLI, 54 syscalls. These are control
measurements only; no trial or compiler support claim.
One first and one fresh private revision each: Claude and Codex defaults,
Antigravity `gemini-4-neon-high` with masked context and embedded server.
No retries. One separate Claude synthesis only after both seals. Native
replay takes `<entry> <score-1.json>` after the seed file, and `native` as
the final report argument. The frozen comparator is the v2 JIT table.
