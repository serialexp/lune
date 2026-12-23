# Native cost graph — handover to @misty-wombat, 2026-12-23

Bart is moving this experiment from the cinch session to its own worktree.
Take ownership in `/home/bart/Projects/lune-aot` on `experiment/aot`.
The last implementation commit is `9820a094`. No work in `cinch` or the
live `lune` checkout is needed. This is a handover snapshot, not a second plan.

## Mandate

Build the **P1 timed probe driver** next. The bigger question is whether a
hand-written Mahina backend can select native code competitive with the best
measured equivalent implementation. Work backwards from real machine code.
Instruction count alone failed: the shortest 26-instruction SmallArray loops
lost every paired comparison to a 34-instruction implementation. Account for
operand dependencies, contention and memory interactions across iterations.
Keep callable and materialized round-trip scores separate; packed buffers are
not Mahina tables. Do not modify the live JIT or specialize for benchmark names.

Read [project rules](../../AGENTS.md), [design 90](../../docs/design/90-native-cost-graph.md)
(especially §§4 and 7), [protocol](README.md), and the first two entries of
[CURRENT_TASK](../../CURRENT_TASK.md). Older entries describe unrelated VM work.
For motivation see [bounds](../bounds/README.md) and [synthesis](../blind/synthesis.md).

## Where to start

- `26e473f8`: `clock.c` and `qualify.py` implement per-thread perf controls,
  independent thread CPU time and rejection rules. `corpus.json` pins 24 known
  examples, **not holdouts**. `split.py` defines the public pairs.
- `9820a094`: `probes.py` emits assembly and checks linked placement, operands,
  branch targets, dispatch and outputs. `probe_driver.c` runs **correctness only**.
  All 256 public loops × 3 trip counts matched; 14 focused tests passed. The
  earlier P0 Zig suite passed 3,513 tests with 2 skipped; not rerun for P1.
- System Python standard library only. No venv, pip or new dependencies. Keep
  Python for offline orchestration, C/assembly for native measurement. Zig is
  the intended direction for later hot graph/search code, not a rewrite now.
  Keep the research loop manual; no new provider runs or automated invitations.

## Next unit and gates

1. Reuse the P0 measurement boundary for trusted generated loops. Keep setup,
   verification, allocation and I/O out of timed loops. Link once, validate the
   actual timed image and record its hashes, addresses, inputs and environment.
   Do not reuse the correctness image's identity for a different layout.
2. Collect raw observations for public pairs in alternating fresh processes.
   Preserve rejection reasons, clock fallback and sibling evidence. Test bad
   counters, wrong targets, ordering, output corruption and bounded workloads.
   Follow the protocol's sample counts. Freeze timed encodings before fitting.
3. **Clock qualification is still blocked.** CPU 3/15 rejected 288/288 cells;
   CPU 6/18 rejected 284/288. Counters worked; sibling activity invalidated the
   runs. Check load before retrying. Do not loosen thresholds, change host policy,
   interrupt others or convert ns to cycles. Uncontrolled measurements are
   observational only. Driver development need not wait for idle hardware.
4. Expand interactions per design §4. Keep `../codec-trial-runs/` private. Do
   not inspect the holdout seed or generate hidden cases while tuning. Freeze
   profile and prediction policy before reveal. P2a must beat both null models
   under §7 before any conditional solver or selection work. No runtime proposal
   without the end-to-end gate. Record progress and commit each tested unit;
   do not push unless Bart asks.

From the worktree root (`<new-path>` means an unused output path):

```sh
/usr/bin/python3 -B -m unittest discover -s aot/cost -v
just cost-probes <new-directory>
mpstat -P 3,15 1 1
# Only after load falls; report is create-only:
just cost-clock <new-path> 3 48 60
```

The direct unittest command avoids a long shared build queue for `just cost-test`.
The P0 Zig run needed a separate `--cache-dir` due to missing cached binaries;
use `-j2 -Dtest-shards=2` for memory pressure. The 31-minute elapsed run included
queueing and GC-heavy interpreter tests, not slow Python probes.
