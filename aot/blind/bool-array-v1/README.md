# Dynamic 3-state boolean sequence trial (`bool-array-v1`) — Gate 1 packet and reference

`TASK.md` and `bool_arr.h` are the complete zero-leak public participant packet. The handwritten x86-64-v3 reference (`reference/entry.S`), isolated judge (`judge.zig`, `cases.zig`), standalone caller (`caller.S`), memory/OOM audit (`audit.S`, `audit.mah`), and whole-process parity harness (`scripts.mah`, `process.mah`, `report.mah`) stay local.

## Standalone wire format

Little-endian 64-byte header: `uint32_t kind` (`0..3`), `uint32_t w[15]`, followed by payload:

- `kind = 0` (`ba_bulk_fill`): `w[0] = n`, `w[1] = fill_count`, `w[2] = patch_count`, `w[3] = query_count`; payload = `BaFillCmd[fill_count]` + `BaPatch[patch_count]` + `int64_t[query_count]`.
- `kind = 1` (`ba_strided_sweep`): `w[0] = n`, `w[1] = sweep_count`, `w[2] = query_count`, `w[3] = init_val`; payload = `BaSweep[sweep_count]` + `int64_t[query_count]`.
- `kind = 2` (`ba_dynamic_ops`): `w[0] = seqs`, `w[1] = count`, `w[2] = full`; payload = `BaDynOp[count]`.
- `kind = 3` (`ba_round_churn`): `w[0..5] = BaChurnIn` (`rounds, max_n, strides, seed, flags, pad`); payload empty.

Output is 48 bytes (six `uint64_t` words: `status` followed by five result words; for `kind = 2`, `(dlo, dhi, count, 0, 0)` where `dlo`/`dhi` fold every observation), plus `BaDynObs[count]` (16 bytes each) when `kind = 2` and `full == 1`.

## Untimed Gate 1 verification

```sh
env ZIG_LOCAL_CACHE_DIR=.zig-cache/bool-array-local zig test aot/blind/bool-array-v1/cases.zig
/home/bart/Projects/cli-number-v1-trial-runs/gate1-vm/mahina aot/blind/test_bool_array.mah
```
