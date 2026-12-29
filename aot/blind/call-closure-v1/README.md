# call-closure-v1 (Phase 2B — Gate 1 Packet, Reference & Harness)

Blind native trial packet for **Phase 2B** of `docs/design/93-whole-program-inference.md`:
closures, shared and loop-detached mutable capture cells, guarded small-set
dispatch, multi-value returns, mutual tail calls, and bounded non-tail
divide-and-conquer recursion.

## Contract and Reference Design

Two freestanding C17 / GNU x86-64-v3 exports (`closure.h`, `TASK.md`):

- `closure_dispatch(const DispatchIn *in, DispatchOut *out)`:
  - **Phase A:** constructs two independent sibling-closure factories
    `(f0_step, f0_adj)` and `(f1_step, f1_adj)`, each owning four shared
    mutable capture cells `(acc: i64, limit: i64, scale: f64, hits: u64)`, and
    runs a state-coupled 4-way guarded dispatch loop for `1..steps` (supporting
    skewed dispatch when `flags & 2` and injected non-callable slot 3 ->
    `CLOSURE_CALL_ERR (4)` with exact 1-based `fault_step` when `flags & 1`).
  - **Phase B:** constructs `1..m` loop-detached closures, each capturing its
    own distinct mutable cells `(acc, scale, hits, step)`, and invokes them
    across `1..rounds` in data-dependent order (`idx = (u % m) + 1`).
  - **Phase C:** computes strict-order wrapping `i64` / IEEE `binary64`
    aggregates, performs a 1-based probe of detached cell `probe` (with OOB
    handling), and releases every acquired mapping (`munmap`) before returning.
  - Validation precedence: `CLOSURE_BAD_ARGS (2)` -> `CLOSURE_OVERFLOW (1)` ->
    `CLOSURE_CALL_ERR (4)` -> `CLOSURE_OOM (3)`.
- `closure_recurse(const RecurseIn *in, RecurseOut *out)`:
  - **Part 1:** 3-state mutual tail-call chain (`state_a <-> state_b <->
    state_c`, `tail_steps = 0..524288`) returning a 3-value tuple
    `(sum_i64, peak_i64, scale_f64)` within a hardware-guarded `64 KiB` stack.
  - **Part 2:** bounded divide-and-conquer non-tail recursion (`n = 0..131072`,
    depth `<= 18`) returning `(sum_i64, peak_i64, scale_f64)` from left and right
    sub-calls and combining them in strict left-then-right IEEE `binary64` /
    wrapping `i64` order with **zero memory syscalls**.

Our handwritten x86-64-v3 reference (`reference/entry.S`) keeps both Phase A
sibling factories fully in registers, uses a `32 B/cell` AoS slab (`m <= 512`
on stack `<= 16 KiB` with zero syscalls; `m > 512` single anonymous `mmap` +
`munmap`) with compile-time `% 61` and runtime exact `u % m` multiply-high
reciprocals, lowers the 3-state mutual tail-call chain to pure register `jmp`s,
and uses a compact register-packed `(rax, rdx, xmm0)` 3-value return ABI
(`48 B`/level -> `<= 864 B` stack at depth 18) for `.Lr_reduce`.

## Local Gate 1 Preview (`../call-closure-v1-trial-runs/audit-preview/`, seed `258641010`, not frozen)

- `reference/entry.S` (`db7c9bd2…`): `.text` `2,407` B (`<= 16,384` B),
  `.rodata` `32` B (`<= 16,384` B), `.data`/`.bss` `0` B (`<= 65,536` B);
  standalone stripped ELF `17,712` B.
- `audit.mah`: 16 cycles of `closure_dispatch(65536, 65536, rounds=2)` +
  `closure_recurse(131072, 65536)` held anonymous KiB at `8 -> 8` across all
  18 `/proc/self/smaps_rollup` samples.
- `process.mah` + `report.mah` (CPU 3): **46/46 regions matched tier-0**, **0
  JIT warm/cold losses**, Phase 2A sealed `previous` (`01477862`) cleanly
  refused all 46/46.
- Selected medians (`warm / cold` ms, peak RSS KiB, syscalls, callable median ms):
  - `dispatch-m=0`: `0.058 / 0.075` ms, `192` KiB, `3` syscalls (`0 mmap`), `0.00010` ms callable (vs JIT `0.363 / 0.931` ms, `4,160` KiB).
  - `dispatch-m=512`: `0.066 / 0.084` ms, `192` KiB, `3` syscalls (`0 mmap`), `0.0062` ms callable (vs JIT `1.130 / 2.193` ms, `5,044` KiB — **17.1× faster warm**).
  - `dispatch-m=65536`: `2.364 / 2.419` ms, `1,920` KiB (`27.4 B/closure` marginal), `5` syscalls, `1.869` ms callable (vs JIT `50.625 / 51.527` ms, `44,020` KiB, `612.6 B/closure`, `1,132` syscalls — **21.4× faster warm, 22.9× less RSS**).
  - `dispatch-skew=65536`: `4.088 / 3.966` ms, `1,920` KiB, `5` syscalls, `3.349` ms callable (vs JIT `76.410 / 86.073` ms, `44,020` KiB — **18.7× faster warm, 22.9× less RSS**).
  - `dispatch-steps=524288`: `1.370 / 1.412` ms, `192` KiB, `3` syscalls (`0 mmap`), `1.332` ms callable (vs JIT `39.122 / 41.860` ms, `4,852` KiB — **28.6× faster warm**).
  - `recurse-tail=524288`: `0.546 / 0.580` ms, `192` KiB, `3` syscalls (`0 mmap`), `0.484` ms callable (vs JIT `30.491 / 31.285` ms, `3,604` KiB — **55.8× faster warm**).
  - `recurse-n=131072`: `0.280 / 0.307` ms, `192` KiB, `3` syscalls (`0 mmap`), `0.233` ms callable (vs JIT `8.352 / 8.820` ms, `4,828` KiB — **29.8× faster warm**).
  - `recurse-mode1=131072`: `0.421 / 0.491` ms, `192` KiB, `3` syscalls (`0 mmap`), `0.367` ms callable (vs JIT `41.714 / 44.320` ms, `4,828` KiB — **99.1× faster warm**).

No claims about compiler support, bounds, outside transfer, or provider results.

## Reproduce (Gate 1 Local Checks)

```
ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local just trial-tools
ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local just trial-judge-test
./zig-out/bin/mahina aot/blind/test_call_closure.mah
./zig-out/bin/mahina aot/blind/call-closure-v1/audit.mah
./zig-out/bin/mahina aot/blind/call-closure-v1/process.mah 3 [saved-seed-path]
./zig-out/bin/mahina aot/blind/call-closure-v1/report.mah <printed-dir> <regions.tsv>
```
