# Closed-shape keyed records v1 — local Gate 1 only

No invitations, freeze, or compiler admission yet. The question is **TASK.md
and record.h only**. Motivated by the Phase 2 prerequisite diagnostic results
([assembly.md](../../diagnosis/assembly.md)): Phase 1 AOT OOMs at `4,413 B/rec`
on `retained_records` while JIT uses `440 B/rec` (`62.7 ms`), and `churn` still
pays `6.3×` over assembly from tagged frame slots and out-of-line helper calls.

## Contract and Reference Design

Two exports model a closed-shape 5-field record `{id: i64, weight: i64, scale:
f64, active: bool, bonus: optional i64}`:

- `record_retained`: allocates and populates `1..n` records, executes `1..4`
  passes of (B1) selective (`flags=0`) or full (`flags=1`) field updates plus
  (B2) sequential in-place indexed partner gathers `row[j]` (preventing loop
  fusion and closed-form collapse while creating genuine SoA vs AoS tension),
  then computes strict-order IEEE binary64 / wrapping `i64` digests, probes one
  1-based element (with OOB support), and releases all acquired mappings.
- `record_churn`: executes a state-coupled `1..n` loop constructing and
  mutating short-lived 5-field records with **zero syscalls** and zero heap
  allocation.

Our handwritten x86-64-v3 reference (`reference/entry.S`) uses a **33 B/record
hybrid layout** in a single allocation: L2-resident `ctrl[n]` (1 B/row: bit 0 =
`active`, bit 1 = `bonus_present`), contiguous `scale[n]` (8 B/row), and
cache-line-packed `core[n]` (24 B/row: `{id, weight, bonus}`). `1 <= n <= 512`
uses a <=17 KiB stack fast path (zero syscalls); `n > 512` uses one anonymous
`mmap` and one `munmap`. Runtime exact multiply-high reciprocals eliminate
divisions in all hot loops. `record_churn` is 100% register-resident.

## Local Gate 1 preview (`../record-shape-v1-trial-runs/audit-preview/`, seed `378254933`, not frozen)

- `reference/entry.S` (`f45f3a96…`): `.text` `1,992` B (`<= 16,384` B), `.rodata` `0` B, `.data`/`.bss` `0` B; standalone stripped ELF `17,264` B.
- `audit.mah`: 16 cycles of `record_retained(262144)` + `record_churn(524288)` held anonymous KiB at `8 -> 8` across all 18 `/proc/self/smaps_rollup` samples.
- `process.mah` + `report.mah`: **44/44 regions matched tier-0**, **0 JIT warm/cold losses**, Phase 1 `previous` (`bc671477`) refused all 44 (`UnsupportedOperation (mul_rk)`).
- Selected medians (`warm / cold` ms, peak RSS KiB, syscalls, callable median ms):
  - `retained=0`: `0.058 / 0.080` ms, `192` KiB, `3` syscalls (`0 mmap`), `0.00009` ms callable.
  - `retained=1024`: `0.067 / 0.090` ms, `192` KiB, `5` syscalls (`1 mmap`, `1 munmap`), `0.0088` ms callable (vs JIT `1.920 / 3.133` ms, `5,908` KiB).
  - `retained=32768`: `0.299 / 0.378` ms, `960` KiB, `5` syscalls, `0.233` ms callable (vs JIT `13.283 / 15.970` ms, `23,572` KiB).
  - `retained=262144` (selective): `2.047 / 3.722` ms, `8,448` KiB (`32.4 B/rec` marginal), `5` syscalls, `1.999` ms callable (vs JIT `185.819 / 187.325` ms, `150,676` KiB, `567.7 B/rec`, `4,243` syscalls — **90.8× faster warm, 17.8× less RSS**).
  - `retained-full=262144` (full): `2.778 / 4.294` ms, `8,448` KiB, `5` syscalls, `2.778` ms callable (vs JIT `243.664 / 241.852` ms, `151,060` KiB — **87.7× faster warm, 17.9× less RSS**).
  - `churn=524288` (`mode=0`): `3.239 / 3.294` ms, `192` KiB, `3` syscalls (`0 mmap`), `3.213` ms callable (vs JIT `105.916 / 108.716` ms, `4,948` KiB — **32.7× faster warm**).
  - `churn-mode1=524288` (`mode=1`): `3.102 / 3.161` ms, `192` KiB, `3` syscalls (`0 mmap`), `3.085` ms callable (vs JIT `120.730 / 120.401` ms — **38.9× faster warm**).

No claims about compiler support, bounds, outside transfer or provider results.

## Reproduce (Gate 1 local checks)

```
ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local just trial-tools
ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local just trial-judge-test
./zig-out/bin/mahina aot/blind/test_record_shape.mah
./zig-out/bin/mahina aot/blind/record-shape-v1/audit.mah
./zig-out/bin/mahina aot/blind/record-shape-v1/process.mah 3 [saved-seed-path]
./zig-out/bin/mahina aot/blind/record-shape-v1/report.mah <printed-dir> <regions.tsv>
```
