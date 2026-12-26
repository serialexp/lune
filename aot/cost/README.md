# Native cost study — Linux x86-64

**Start with [CPU findings by phenomenon](FINDINGS.md)** before adding probes
or assigning costs. Update that record when a measurement changes a conclusion.
This log covers qualification, public profiles and mixed-path experiments.
[Design and stop conditions](../../docs/design/90-native-cost-graph.md).
No VM or frequency policy changes. Only explicitly approved isolated runs
temporarily change CPU availability to other workloads.

```sh
just cost-test
just cost-verify                         # requires the private sibling archive
just cost-clock /tmp/new-run.json 3 48 300
```

The last command compiles a non-PIE control and runs 48 pinned fresh processes.
The optional last argument budgets 300 seconds **total** to look for quiet
250 ms lead-ins. After that, remaining attempts run unconditionally. Reports
are create-only. Exit 1 with a report means do not calibrate. For a fallback
drill use `python3 -B aot/cost/qualify.py /tmp/no-perf.json --no-perf`.

## Isolated Ryzen run

`just cost-isolated ../codec-trial-runs/<new-directory>` as the normal user,
only with host-owner approval. This is specific to the 9900X with CPUs 0–23,
SMT siblings 3/15 and systemd with cgroup v2 isolated partitions. Preview the
exact service arguments with `/usr/bin/python3 -B aot/cost/isolated.py --dry-run
<new-directory>`. The recipe asks sudo to launch that transient unit; never
run repository code as root. For agent runs use the sudo approval tool for
the printed systemd-run argv directly, and check release afterward.

The top-level `mahina-cost.service` requests CPUs 3 and 15. Only its fixed
pre-start `tee` runs as root, writing `isolated` to the service's own
`cpuset.cpus.partition`. The kernel excludes both threads from ordinary
workloads. The unprivileged worker, compiler and children use CPU 3 only.
No other unit properties change. Verify `reservation.json`, both effective
masks, sibling exclusion from user/system/init, and CPU affinity before and
after controls and at each probe round. Keep the existing screens: interrupts,
shared caches and package-level interference remain possible. Do not combine
`isolated-smt-idle` and observational samples.

Systemd removes the partition on service exit, failure or 13-minute timeout.
Disconnecting the waiting client is not necessarily a service stop. To abort,
stop only `mahina-cost.service` with host approval. Check that the cgroup
has disappeared, `cpuset.cpus.isolated` is empty and `user.slice`,
`system.slice` and `init.scope` have effective CPUs 0–23. The recipe checks
this after `systemd-run` returns. A failed P0 gate skips all images. Inspect
`clock.json` and `summary.json`; missing summaries are incomplete runs.

2026-12-24, `../codec-trial-runs/isolated-ryzen-v1`: 479.732 s, all 288
clock cells accepted. All 288 contexts reached at least 23/24 clean pairs:
public 3,070/3,072, interactions 3,071/3,072, operands 768/768. Six cells
failed the sibling screen. Verified raw order, counts, environment, image and
raw hashes and release. No fitting during collection or holdout observations.

- Clock SHA-256 `8f78f57db5ea253cc489ebaa77b2ba1aa3a6a620073b4d5f38d43fe647eca858`
- Reservation `00ff6b42fe12a049e0c7b95e742fa18fb2b10666f97fff80cdf4e1a9fb1b29cd`
- Summary (includes manifest and raw hashes) `6a5ef5c5dda198d5f95cee2728dee6e631fc6890805cb9982003b35e4cff338a`

## Isolated evidence freeze v1

`just cost-evidence` verifies the private `isolated-ryzen-v1` archive against
those three recorded roots. Preserve the acquisition sources at `76799d1c`:
a changed generator, measurement header, driver or screen requires a new
freeze. The roots bind all three manifests and raw streams. Check each ELF,
assembly and listing against its manifest; reconstruct the public descriptors,
linked operands, addresses and expected output hashes. Replay P0 from raw
controls and each process in striped order, checking counters, rejections and
summaries. No archived code is executed. Timed output bytes were checked at
collection, not retained for replay. The per-arm samples returned to analysis
are only the 3,070 whole clean **public** pairs, in A/B order even on BA rounds.
Diagnostics are verified but never returned. No holdout is needed or opened.

## Measured Ryzen profile v1

`just cost-profile <new-file.json>` reruns evidence verification, then emits
only the public calibration profile. Local file `../codec-trial-runs/ryzen-measured-v1.json`,
SHA-256 `33ed622ee4bad3a507940fbee1773e0520cb5e0d2f42fb23af6a1bdfb9e19fdd`.
Two generations compared byte-identically. Replay + analysis: 0.45 s,
28,388 KiB peak RSS (offline budget 10 s / 64 MiB). The raw stream is read
once per generation; retain at most 128 × 24 public cycle pairs. No kernel
settings, counters, candidate timings or hidden descriptors needed at replay.

The unit is **core cycles per complete loop trip**. Each arm has a median
and relative MAD on the same accepted pairs. `cycles_per_body_op` divides by
body length without subtracting branch overhead; not a standalone latency.
The context statistic is the median of paired A/B ratios, not the ratio of
medians. Bootstrap whole pairs with replacement (10,000 draws, seed 123456789).
Sort ratios first and share resampled middle-rank histograms for equal sample
counts. Inclusive linear interpolation at 2.5% and 97.5%; intersection with
[0.97, 1.03] including endpoints is a tie. These are marginal intervals.

| Public class | A faster | B faster | Tie |
| --- | ---: | ---: | ---: |
| One vs two sweeps | 32 | 0 | 0 |
| One vs two recurrence chains | 0 | 32 | 0 |
| Front end, offset vs offset + 7 | 2 | 2 | 28 |
| Forwarding, overlapping vs disjoint | 0 | 16 | 16 |

Sweeps change the amount of work. At fixed work, 32 register multiplies
(context 46) took 96.076 cycles in one chain vs 48.040 in two. A 16-add
loop went from 3.322 to 4.007 cycles at offsets 8→15, but 4.006 to 3.322
at 24→31. With zero filler, the aligned 8→4 same-start reload tied its
control (~1 cycle); the +2 contained reload took 7.938 vs 1.001 cycles
(context 112), and the byte store with a qword reload at −2 took 14.014 vs
1.001 (120). These are distinct placements and whole recurrences; no common
per-load charge or fixed queue capacity follows.

Null A fits 256 equally weighted arm medians by two-column NNLS without
intercept: 0.408640 × linked retired instructions per trip (including loop
control, validated against counters) + 3.151767 × overlapping store/load
pairs. Median absolute percentage error **90.41% on training data**. Neither
coefficient is a hardware parameter. No null B, holdout evaluation or
prediction claim yet. Four distinguishable public front-end pairs do not
meet the ten-pair threshold for validation; only unseen pairs count there.

## Ryzen constraint profile v1

`just cost-calibrate <new-file.json>` consumes the exact measured-profile
hash above. Local `../codec-trial-runs/ryzen-constraints-v1.json` SHA-256
`6c93332f3a668152e5413101e6f4401ffac7e1336b02ad35735f145aac525a74`.
Two builds compared byte-identically. One bounded profile read, linear scans
and small group medians (0.03 s, 20,948 KiB; budget 5 s / 64 MiB). No raw
process data, diagnostic timings or private cases enter this fit.

| 64-bit form | Tied destination cycles | Eight-lane cycles/body op | Interpretation |
| --- | ---: | ---: | --- |
| `add dst,rcx` | 1.001 | 0.207–0.250 | Layout-sensitive loop demand |
| `bswap dst` | 1.001 | 0.2073–0.2074 | Effective loop demand |
| `imul dst,rcx` | 3.002 | 0.3755 | Recurrence alone can explain the stream |
| `ror dst,7` | 1.001 | unknown | Only one/two-chain estimates |
| `xor dst,rcx` | unknown | 0.2076 | No serialized probe; no estimate |

Lag is the median of cycles per operation across single-chain arms. Stream
cost uses the two placements of the longest eight-lane port arm (16 body ops).
Ranges are min/median/max of arm medians, **not** confidence intervals or
hard bounds. Combine chain depth × lag and length × effective demand by max,
not addition. If the low stream cost × 8 is within or below 103% of the high
lag, do not infer a separate bottleneck: center on recurrence and retain the
stream in the upper scenario. This is a descriptive sensitivity rule, not a
paired significance test. It cannot identify individual ports, untied source
lags, flags or the cost of a mixed stream. Never treat null fields as zero.

The audit scores 144/256 public arms; median absolute percentage error is
0.031% vs null A's 64.65% on that same subset. Of those, 106 arms were not
direct parameter inputs (0.080% vs 71.08%). All remain training data. The
pooled figure hides the front-end gap: the 32 modeled add-layout arms have
13.21% median and 18.89% maximum error. The model ignores alignment and so
cannot distinguish the two arms of any placement pair. This is not null B,
a finite-window prediction, or validation of candidate selection.

Keep 16 forwarding groups keyed by store/load width, signed displacement
and gap, each with two observed placements and paired disjoint controls.
Distinguish exact, contained at start, contained at nonzero offset and partial
coverage. Independent gap adds do not establish issue separation. Until
readiness, drain and replay are bounded, no forwarding lag, ranking or
prediction is exported. All 64 memory arms and 48 XOR arms remain unscored.

## Clock protocol v1

Each process warms both loops for 4M iterations, then measures the Cartesian
product of 1M, 4M, 16M iterations and two bodies (empty, 16 dependent 64-bit
increments). Reverse all six cells on alternate processes. The two loops
start at 64-byte boundaries. Verify the final accumulator and loop count.
The empty loop measures loop overhead; **do not subtract it** from the chain:
branch work overlaps execution. No allocations, syscalls or sampling inside
the loops. Work and output grow linearly with process count (maximum 120);
keep six readings per process, not one record per iteration.

Each cell opens a fresh Linux perf group on the current thread (`pid=0`,
`cpu=-1`, no inheritance, kernel and hypervisor excluded). Hardware type 0,
configs 0/1 in group order: CPU cycles and retired instructions. Group enable
and disable bracket CPU checks and thread CPU clock reads around the loop.
Small fixed user-space wrapper costs are included, not modeled away. Times
are ns; enabled/running are the kernel's raw group times. Never scale counts.
Preserve failed rows with errno (forced fallback uses ENOSYS). Keep raw
thread CPU ns even without counters. Report paired empty/chain ratios and
last-four versus first-four median drift across all usable clock pairs,
including uncontrolled ones, labeled observational. Neither those ratios nor TSC are cycles.

Reject migration, clock/counter failure, nonpositive values and multiplexing.
Require observed sibling busy ≤5% over the entire process window including
warmup (busy/total ticks from `/proc/stat`, idle and iowait excluded from
busy). Also bracket each cell outside the perf group with sibling task
runtime from `/proc/schedstat` (field 7 after the CPU label, ns); require
its delta ≤5% of measured thread ns. Missing or regressing observations
fail closed. This second screen conservatively includes setup; scheduler
accounting may lag a running task. Neither screen proves isolation. Only
the 9900X can qualify under this desktop protocol. See below for C8a. Require at least nine accepted rows
per cell, at least nine and ≥75% within 5% of median cycles/iteration,
relative median absolute deviation ≤3%, and median instructions/iteration
within 0.5% of 2 or 18. Within each body require largest/smallest median
cycles per iteration ≤1.05 across sizes. No target cycle count assumed.
These are experiment admission criteria, not machine-speed unit tests.

## Corpus v1

[Manifest](corpus.json): five originals (including historical Codex C),
three revisions, synthesis and fifteen bounds experiments. All 24 are
**known diagnostics**, neither calibration nor unseen evidence. Preserve
separate identities even for coincident code. `just cost-verify` recompiles
one entry at a time inside the original [sandbox](../blind/trial.py),
checks the manifest and archived linked ELFs and disassemblies. No participant
is executed by this step. The private `../codec-trial-runs/p0-v1/` archive
holds the linked images, caller and entry listings and holdout seed; never
export these to participants. Only hashes and symbol addresses are public.

The static link uses the original judge and flags plus `-static -Wl,-z,noexecstack`.
The manifest seed is for future replays, not a claim about historical runs.
Inputs, validation and ordering are fixed by the hashed [judge](../blind/judge.c):
1..10, 64-byte aligned arrays, descending iterations, 50k then 1M, one
warmup and 13 rotated repetitions per size. Score callable and materialized
separately. If adding instrumentation changes layout, freeze a new image;
never attribute old timings or addresses to it.

## Preregistration for P1/P2a

[Descriptor generator](split.py) v1 fixes 64 contexts per class. Fit on
32 public contexts only; after freezing the profile and predictions policy,
use the committed private seed to select 20 of the other 32 without replacement.
Never generate the private partition while tuning. Each context yields a pair:

| Class | Context | Pair |
| --- | --- | --- |
| port | operation, independent lanes, loop offset mod 64 | one vs two sweeps of the lanes per iteration |
| latency | operation, chain length, loop offset mod 64 | one recurrence vs alternating two independent registers |
| front | operation, body length, loop offset mod 64 | same eight-register rotation at offset vs offset + 7 |
| forward | (store width, load width, load minus store), gap, store offset mod 64 | overlap vs load shifted +128 bytes |

Integer forms are 64-bit register operations, with a distinct nonzero source
for binary instructions and rotate immediate 7. Forward uses one hot aligned
page, store at byte 256 + offset, one youngest producer, zero-extending narrow
loads, independent integer adds for the gap. Only exact, contained and the
listed partial overlap are in scope; unknown replay is unsupported, not a
free operation. Freeze actual encodings, register mapping, scratch lifetime,
inputs and linked probe generator **before** fitting; reject duplicate effective
cases or cross-partition collisions. A changed generator requires a new freeze.

Primary scenario is the idle sibling; controlled sibling arithmetic is separate.
Use 24 alternating fresh process pairs per context, require ≥12 accepted pairs.
Bootstrap 10,000 paired resamples with seed 123456789, percentile 95% interval
on median ratios. Apply [§7](../../docs/design/90-native-cost-graph.md#7-validation-and-handoff)
unchanged (including coverage, ties and inconclusive cases). Fit null A by
nonnegative least squares on calibration cycles per iteration against retired
instruction count and overlapping-pair count without intercept. Null B is the
maximum of recurrence and resource floors. Compare pooled errors on identical
supported cases only. No tuning after reveal; reserve a fresh split if needed.
## 2026-12-23 — clock not qualified under contention

9900X family 26 model 68, microcode `0xb404023`, Linux
`7.0.11-76070011-generic`, powersave, CPU 3 / sibling 15. With 48 processes
and 300 seconds of idle admission budget the sibling consumed 341/443 ticks
in the observed windows. All 288 cells had positive unmultiplexed counts
and no observed migration, but **all 288 were rejected for sibling activity**.
No cycle estimate is admitted. At 16M iterations the observational median
chain was 3.286 ns/iteration; the paired empty/chain ratio was 0.07059 and
drifted +6.37%. This is not a substitute calibration.

Raw environment, linked control, process order, times and counters:
`../codec-trial-runs/p0-v1/cells.json` relative to checkout root, SHA-256
`1a49ade4a11b8f02a05e753db019e282950551fb11b67cac767d1e611a88f185`.
Retry on a quiet host with a new output path, not a wider acceptance band.

## 2026-12-24 — Ryzen clock qualified on CPU 3 / sibling 15

With 48 processes and 60 seconds of admission budget, 190/288 cells
survived; sibling activity rejected 98. In 1M/4M/16M order, empty controls
had 32/31/30 samples and medians 1.00050/1.00056/1.00157 core cycles/trip;
the 16-add controls had 32/33/32 samples and 16.00678/16.00853/16.00775.
Worst relative MAD 0.121%. This qualifies the clock for this environment,
not the individual probe contexts, a different machine or a fitted profile.
`../codec-trial-runs/p0-v1/quiet-3-v3.json` SHA-256
`f9ca75626f044bedf09441df212e035dcae5b499528ba8f2c49d6db82e63b443`.

## P1 — public correctness image

Run `just cost-probes <new-directory>` with system Python 3, GCC and GNU
objdump. This builds a non-PIE executable, not a timed profile. The directory
holds assembly, ELF, disassembly and manifest. No holdout seed is read.
Archive `../codec-trial-runs/p1-public-v1` from checkout root; ELF SHA-256
`03c57f7aada8e3cc7bee4f41b9db255c85cd1f91ba1cc7d2aaa1b088f6e86afd`.

128 pairs use r8–r15 (reversed for front-end rotation), rcx as a fixed source,
rdx as counter and rax for the store/load recurrence. Gap adds change program
distance, not guaranteed issue distance. Check dispatch pointers, instructions,
back edges and linked addresses. Compare nine registers and the entire guarded
page against an independent reference after 1, 2 and 17 trips. One build,
one disassembly and one process; no allocation or I/O inside generated loops.
All 256 loops and 768 executions took 0.34 s and 29,364 KiB peak RSS locally;
budget 5 s and 64 MiB for this offline check, not a CI timing gate. Freeze a
new manifest for timed code.

CPU 6/18 retry (`p0-v1/quiet-6.json`): 284 of 288 cells rejected for sibling
activity. The four remaining observations cannot qualify any class.

## P1 — source audit, 2026-12-23

- [AMD Zen 5 optimization guide 58455, rev 1.00](https://docs.amd.com/v/u/en-US/58455_1.00)
  is the vendor reference, not a measurement of this machine. No tables copied.
- [uops.info XML](https://uops.info/xml.html) includes XED-derived operands
  and measured data. For [two-register 64-bit IMUL](https://uops.info/html-instr/IMUL_R64_R64.html)
  the Zen 5 row distinguishes operand latency from loop and unrolled throughput;
  its executed micro-op count differs from the documentation column. Do not
  infer scheduler reservations from either count. The Zen 4 throughput is
  different. No redistribution grant established for the dataset here; do not
  vendor it. The register case does not price memory forms or store/load pairs.
- Local `llvm-mca-18 -mcpu=znver5` warns and ignores the target; `znver4`
  is the newest listed AMD model. Do not use fallback output as Zen 5 evidence.

This is an initial audit, not exhaustive coverage. No external model values
enter the profile. The interaction image below adds shuffle, mixed streams and boundary
coverage, branch adjacency, calls, vector transitions, operand readiness and
fanout. Queue capacities, actual issue separations and replay remain unknown.

## P1 — public timed image v1, striped collection

`just cost-timed <new-directory> 3` collects **observations only**. Use
`/usr/bin/python3 -B aot/cost/timed.py <new-directory> --cpu 3 --no-perf`
for a forced fallback drill. No P0 pass is implied by a completed run or
by a context meeting its pair minimum. No cycle fit or holdout access.

- Build once with `-DTIMED`. Check the actual ELF's disassembly, dispatch
  table and short outputs before timing. Freeze the manifest before the first
  sample; record the entry and aligned data page address from each process.
  Compare all nine registers and 4096 bytes after every timed probe. The
  forwarding reference needs at most nine steps: a shifted byte leaves the
  eight-byte store range within eight loads, then one final store suffices.
- For each adjacent pair of manifest entries run 24 fresh **process pairs**,
  alternating AB and BA. Each child warms the P0 dependent chain (4M) and its
  assigned probe (1M), then measures the chain (4M) and the reset probe
  (1,000,001 trips; odd to exercise involutions). Fixed batch counts only.
  No output, verification or allocation inside the generated loop. The
  `chain=0` cell here is the probe, not P0's empty loop.
- Use the P0 group, thread clock and both sibling screens above. Require
  retired instructions within 0.5% of linked loop count × trips for each
  otherwise clean cell. Reject a pair if any of its four cells fails or the
  model is wrong. Count each reason once per affected pair; counts can overlap.
  Require 12 clean pairs per context. Report each arm's observational median
  thread ns/trip, paired probe/chain ratio and drift as in P0. Never substitute
  these for cycles. Bootstrap comparisons belong to the later prediction gate.
- `runs.jsonl` streams in process order. Only `summary.json` marks completion;
  a validation failure or changed environment leaves an incomplete directory.
  Work scales with processes × trips × body length; retain expected outputs
  once per image. Stream and hash the raw records, holding only the current
  pair plus two series of at most 24 timing tuples per context. Full workload:
  128 contexts, 6,144 children, 12,288 cells. Offline budget 10 minutes and
  64 MiB peak RSS, not a test assertion.

### Collection order `striped-v1` (all timed images)

The manifest freezes `context_rounds` before sampling. Each of 24 rounds
visits each context once. Keep the two fresh processes together, AB in even
rounds and BA in odd rounds (zero-based). Read `runs.jsonl` by `context`
and `repetition`, not chunks of 48. Summaries remain in context-ID order.
Earlier manifests without `context_rounds` collected all 24 pairs of each
context consecutively.

Split each round into eight equal blocks. Block `b` in round `i` contains
context IDs congruent to `b + 3*i` modulo 8, sorted by ascending SHA-256 of
ASCII `round-v1:<i>:<context>` (decimal IDs). Each public block mixes four
contexts from each class. Each context appears in every quarter three times
per arm order, with more than half a round between visits. These are positions
in the process sequence, not equal amounts of elapsed time. The order never
depends on measurements. No retries, extra samples or changes to rejection.

This spreads interference; it cannot create quiet time. Reassigning only the
3,072 chronological pass/fail slots from the v3 archive to this schedule
would distribute its 913 clean pairs across all contexts (previously 32 got
none), but only 3 instead of 34 would reach 12. This is an illustration,
not a hardware comparison: different probes take different amounts of time.
A full image needs at least 1,536 clean pairs even with perfect balance.

### Original public archive (context-major)

2026-12-23, CPU 3/15: 210.91 s, 32,848 KiB peak RSS. All 6,144 outputs
matched and all instruction counts were within tolerance. Sibling activity
rejected 10,382/12,288 cells. Only 168/3,072 pairs survived, at most 11 in
any context. **No context met the minimum.** No cycle calibration.
Archive `../codec-trial-runs/p1-timed-v1` relative to checkout root, SHA-256:

- ELF `7fad08c8814d23b4fac979e8a067d20f8a426791179eabb32f21c9f5731cf1d0`
- Manifest `b4bb795d9bacfccb0ccf79ea3559e5658406cd4e00b96ad135689c1663c962de`
- Raw `71cb1010ced2e04f8ea36e3863372549b0cc79ee67b07f78fdbd4c2ad20d12b9`

## P1 — interaction diagnostics v3

`just cost-interactions <new-directory> 3` uses the timed protocol above with
an independent linked image and **no change to the preregistered split**.
These are known diagnostics, not additional validation pairs. For a short
correctness check only, run `/usr/bin/python3 -B aot/cost/probes.py --image interactions <new-directory>`.

- **9 mixed pairs:** 13 integer multiplies and 13 independent rotates, adds
  or YMM byte shuffles. Use 1, 2 or 4 chains per stream. Interleave vs group
  the same operations, preserving per-register dependencies. This tests order
  sensitivity, not a direct measurement of a specific shared execution port.
- **4 shuffle pairs:** 13 `vpshufb` (byte reversal) or `vpshufd` (dword
  rotation) operations, XMM or YMM, one chain vs four. Each 128-bit lane
  is independent. Vector inputs and outputs occupy 32-byte slots from byte
  512. Setup, writeback and `vzeroupper` are once per call outside the loop.
- **51 memory pairs:** 1/2/4/8/16/32-byte stores; exact reload, one-byte
  displacement and half-width contained reload for widths ≥2. For a byte
  store use exact or an eight-byte reload starting two bytes earlier. Compare
  with a disjoint load displaced another 128 bytes. Place the store at 1536
  or centered on 2048 (line) or 4096 (page); a byte store starts at the edge
  rather than straddling it. The disjoint arm matches line offset, **not**
  page crossing. Compare the line and page placements before attributing a
  difference. A 16→8 pair includes `vmovq` back to XMM; a 32→16 pair uses
  the VEX load's implicit upper-half clearing. No forwarding penalty inferred.
- **16 fusion pairs:** one or eight never-taken `je` branches after `test`
  or `cmp` of the fixed nonzero source. Move one NOP from before the flag
  producer to between producer and branch. The branch stays at the same
  offset. Loop offsets 0/11/27/59 put the first test-branch across 16/32/64
  byte boundaries or away from them. An unexpected taken branch skips the
  accumulator. Adjacency is the intervention, not proof of fusion.
- **12 call pairs:** 1/4/16 inline adds vs the same adds through direct
  calls to a 64-byte-aligned `add; ret` leaf. Loop offsets 0/13/29/61.
  Keep the stack aligned before calls; verify linked targets and helper
  instructions. Count the dynamic path (three instructions per called add).
  The comparison includes stack traffic and changed code footprint.
- **4 transition pairs:** broadcast a qword to YMM and extract its upper
  lane before a legacy `paddq` or VEX `vpaddq` accumulator update. Contrast
  `vzeroupper` with a three-byte NOP before that update, once or four times
  per trip. The VEX pairs control for clearing without legacy SSE. Compare
  both contrasts before attributing any difference to transition cost.
- **18 readiness pairs:** store a qword at 1536 and reload at +0, +1 or
  +128. In both arms multiply the previous load by the odd source 2 or 12
  times, subtract the original and mask with 7. The result is zero because
  an odd square is 1 modulo 8. Select that dependent zero vs a ready zero
  for just the store index, store data (`lea`), or load index. Same bytes
  in memory and same loop length, different dependency paths. These are
  readiness interventions, not fixed issue-cycle distances.
- **2 alias pairs:** delay the store index as above, then load at +4032 or
  +4096. Both disjoint loads are on the second page, aligned to a line;
  only the latter matches the store's page offset. The cache set and data
  also change; this does not uniquely identify a disambiguation penalty.
- **12 pressure pairs:** 16 serial multiplies and a low-nibble mask carry
  the value 8 between trips. Feed that result or a ready 8 to 8/32/64/128
  integer adds, XMM adds (one `vmovq` source for the low qword),
  or indexed qword loads. Rotate six destinations. Loads cover distinct
  addresses 1544 through at most 2560; only the last load per register is
  live out. Check every linked operand and the full retired count, not
  just live-outs. Scheduler, rename, retirement and load limits may overlap;
  do not read queue capacity directly from a timing change.

Two contiguous writable pages between inaccessible pages, with nonuniform
input bytes. Verify all 8192 bytes plus the nine scalar results after each
run. For shifted loads each byte walks out of the store range or is fixed;
the reference needs at most 33 steps even for a million trips. No per-trip
heap allocation or I/O. Budget 10 minutes and 64 MiB peak RSS for 128 contexts ×
24 fresh process pairs, not a CI speed assertion.

### v3 striped archive (128 contexts)

2026-12-24, CPU 3/15: 205.31 s, 36,012 KiB peak RSS. Same ELF as v3.
Verified all 6,144 outputs and process positions, all 12,288 instruction
counts within 0.5%, and all per-context clean counts against the raw stream.
Sibling activity rejected 5,230 cells. 1,451/3,072 pairs survived, 7–17 per
context; 54/128 reached 12. None were empty. Different interference means
we cannot attribute the higher total to order. Still insufficient for a full
image. Archive `../codec-trial-runs/p1-interactions-v3-striped`:

- Manifest `ba0771d40b14291036dc9fea67e105920c71a9b40b48f9c166a167d6b1f53e7f`
- Raw `0797258013db9a69a421c4209b618ff3266217bdfa1a78eb32479161906e8f19`

### v3 archive (128 contexts, context-major)

2026-12-24, CPU 3/15: 226.66 s, 35,868 KiB peak RSS. Environment and
measurement header matched the qualified Ryzen controls. All 6,144 outputs
matched, all 12,288 retired counts within 0.5% including rejected cells.
Sibling activity rejected 7,455 cells. 913/3,072 clean pairs; 34 contexts
met the minimum (5 mixed, 13 boundary, 7 fusion, 5 calls, 1 transition,
3 pressure). No readiness or alias pair group reached 12. Observations
only; no fit. Archive `../codec-trial-runs/p1-interactions-v3`:

- ELF `02c0b6e3f0fddfa7573cbc607aa9a0e2f6d1ea7c4aba81b6ef01ec1cccfc7c9f`
- Manifest `d85d080348f8073d3a4307217ca56c209fdd79cd4e379cc25a4506078754b916`
- Raw `2b69b68a501638bc0680e22f0e9613323a873f12e91db4436582c70b2ad037cd`

### v2 archive (96 contexts)

2026-12-24, CPU 3/15: 161.97 s, 32,672 KiB peak RSS. All 4,608 outputs
matched. Independently checked retired instructions within 0.5% for every
cell, including rejected cells. Sibling activity rejected 7,498/9,216 cells;
197/2,304 pairs survived. Only two mixed and four shuffle contexts met the
12-pair minimum; none of the new front-end contexts did. No calibration.
Archive `../codec-trial-runs/p1-interactions-v2` relative to checkout root:

- ELF `86cfec0a4d48dca386027b2eab41a73ddc5f3656e5877254fda8318e19cb0425`
- Manifest `f944632b8a9d594fe695dea64d00d5390145c73978dfdd319ec0b7d7dfcf4517`
- Raw `97666566a5d9ffc3c85121d060e580aadbac8d37fbb6dbb1363b3a170e7506db`

### v1 archive (first 64 contexts)

2026-12-23, CPU 3/15: 130.47 s, 32,672 KiB peak RSS. All 3,072 outputs
and retired instruction counts checked. Sibling activity rejected 5,910 of
6,144 cells. Only 11 of 1,536 pairs survived (maximum three per context).
No context reached 12, no calibration. Rebuilding the original public timed
ELF with the updated driver reproduced its SHA-256 exactly.
Archive `../codec-trial-runs/p1-interactions-v1` relative to checkout root:

- ELF `c49efde8926b48a51bc7f1c9e2c923da5ff5dac149546aa94e1c83cc8375e714`
- Manifest `4994cf6d48d3deb53b3416786ffad4f08dec04bc029c82e2b5f01efe136bf18a`
- Raw `65007376b0cb3d4e8074249ab8751b99a7e97620e08d9150cfab4fda7a81d51a`

## P1 — operand diagnostics v1

`just cost-operands <new-directory> 3` uses the same striped protocol with
32 contexts, 1,536 processes and a separate ELF. Short check only:
`/usr/bin/python3 -B aot/cost/probes.py --image operands <new-directory>`.
Each image has its own case IDs and manifest, at most 256 loops. The new
image does not add cases to the training or validation split.

- **8 carry pairs:** `bt` selects a set or clear bit (0 or 5) of the fixed
  source. Move `inc` from before `bt` to between `bt` and `adc`. It writes
  other arithmetic flags but preserves carry. Check both accumulators at
  1/4/8/16 copies per trip. This tests placement, not an assumed merge cost.
- **8 partial-write pairs:** write the low byte or word of r8, then read the
  full register in an add. Contrast with zero-extension into r8d at the same
  unrolls. Only the partial arm carries the previous high bits. Outputs differ
  by design; byte `mov` is also one byte shorter than `movzx` per copy.
- **16 division pairs:** 32/64-bit `div` (positive dividend) and `idiv`
  (negative dividend), one or four independent divides per trip. Vary only
  dividend magnitude at divisor 7, or divisor magnitude at a fixed wide
  dividend. Explicit `movabs` keeps paired layouts equal. Clear edx or
  sign-extend with `cdq`/`cqo` before each divide. Move the trip counter from
  rdx to saved r15; verify the linked move and back edge. Accumulate both
  quotient and remainder, including 32-bit destination zero-extension.
  The contrast measures operand sensitivity, not dependent divide latency.

References use closed forms independent of trip count. Keep the same guarded
8 KiB region and output checks. Offline budget 3 minutes and 64 MiB peak RSS.

2026-12-24, CPU 3/15: 50.68 s, 31,132 KiB peak RSS. All 1,536 outputs
and process positions verified. Retired instructions within 0.5% on all
3,072 cells. Sibling activity rejected 1,802 cells; 171/768 pairs survived,
no context reached 12. No calibration. `../codec-trial-runs/p1-operands-v1`:

- ELF `0533cd0a299978e5082b5a9311a1cd308278ec14b7f2bbd6ae3b2bf3544c751d`
- Manifest `6689663889be17afc56394c2c64a882cd362a0106382190967b0abba21c92071`
- Raw `ab61200d40d19ce0f430a5486be30977f074624e917dd6e23212317358397ea7`

## Manual AMD runner — separate C8a target

Requires a Gothab pool labelled `pt-amd` pinned to AWS `c8a.large` (EBS,
no local disk requirement), both cores available, system Python 3.10+, GCC,
GNU objdump and taskset. The existing `bench-suite` remains the default.

```sh
gt profile native-cost-amd                     # 48 processes, 288 control cells
gt profile native-cost-amd --input suite=full  # fresh controls, then all three images
```

The [manual workflow](../../.gothab/workflows/native-cost-amd.yml) first
records the guest fingerprint. Require Amazon EC2 DMI identity, exact SKU,
x86-64 AMD EPYC family 26, CPUs 0–1 online and CPU 1 reporting only itself
as a thread sibling. The Python process and compiler use CPU 0; individual
measurement children use CPU 1. No host policy changes or elevated privileges.
This does not reserve the CPUs against kernel or other guest activity.

Use the desktop counter, scaling, stability and instruction gates unchanged.
On this verified no-SMT target **only**, record `sibling_ns=-1` (not applicable)
and `steal_ticks=[steal,total]` for CPU 1 from `/proc/stat` across each child.
Require positive total ticks and zero observed steal. Guest accounting can
miss interference, including interference invisible to the hypervisor's guest
interface; a zero is not proof of isolation. Never pool EPYC and Ryzen data.

The `native-cost-amd-raw` CI output retains the environment and clock report,
including errno and independent thread times if the PMU is unavailable. The
Gothab contract fails on unqualified controls and the driver skips all probe
images. A full run requires all 128 public, 128 interaction and 32 operand
contexts to meet the pair minimum. It retains linked images, manifests, raw samples and
summaries. No retries, calibration, holdout access or inference from GHz.
The first real runner run must establish PMU availability and guest identity;
local simulated controls do not establish either.
## Mixed SmallArray dependency graphs v1

`just cost-graphs <new-file.json>` reads only the 15 known `bounds-v1`
`linked.txt` files in the frozen P0 archive. Each listing must match its
`corpus.json` digest. No code is executed and no timings enter this step.
The hand-authored [frontend](smallarray.py) is specific to those linked
images, not a decoder for arbitrary assembly. It follows the steady-state
successful round trip from 0x4044c8 through argument setup, call, body, ret,
result check and taken loop branch. The earlier correctness call is not timed.
`body_range` is half-open. Keep program order, including overlapping output
stores, exit targets and the stack slot. The graph is not a license to reorder.

[Periodic RAW edges](dependencies.py) join a write slot to a read slot by
zero-based operation and operand indices, byte range and iteration distance.
Use the last writer of each byte; untouched bytes are invariant inputs.
The judge supplies separate wire, values, out and checksum regions. RIP-relative
constants use absolute addresses; the return slot is relative to the call.
Distinguish address and data, partial writes, VEX and 32-bit zeroing, implicit
multiply/divide operands and the consumed flags. This is architectural dataflow,
not micro-ops: in particular RSP edges do not price the hardware stack engine.
No WAR/WAW issue constraints or costs are inferred. All lags remain null.

The 64-operation limit covers the largest observed 43-instruction caller plus
body. Construction is linear in listing bytes and touched operand bytes; no
iteration unrolling. All 15 graphs took 0.13 s, 20,960 KiB peak including just.
Two generations matched SHA-256
`00e556dd57045f29678dcf6c9231b79cd6cd1b16b6de8307298440b3bfafe5fb`.
Tests cross-check each read byte by a reverse walk when listings are installed.
Ten bodies read the changed byte through two overlapping loads; five rebuild
it in registers. All fifteen carry the checksum store into the next addition.
The other nine corpus entries, separate callable modes, full cost binding, window
simulation and checked bounds are outstanding. No ranking follows from this.
## Mixed path observations v1

`just cost-mixed <new-file.json>` replays `../codec-trial-runs/isolated-mixed-v1`
(summary SHA-256 `286914a84d12262155155fb78910709398fe5902981b2d6adac36037132442e3`)
against the frozen graphs, candidate ELF constants and Ryzen constraints. The
register profile has **no exact lag match** for the memory-source reduction
forms. Do not substitute register IMUL for a memory-source multiply or count
zero-high XOR as a dependence on the old high half. [Bind](mixed.py) by
intersecting forward and reverse reachability around the carried checksum
edge and checking the entire reduction sequence, not by candidate name.

[New probes](mixed_probes.py) are separate from the frozen acquisition images.
`/usr/bin/python3 -B aot/cost/mixed_run.py <fresh-directory>` checks the host
and prints the transient command; execution requires explicit host approval
as above. The 52.726 s run released CPUs 3/15. P0: 288/288 cells admitted.
64 loops checked at 1, 2, 17 and 1,000,001 trips; 768/768 striped process
pairs clean. Four loop offsets (0, 16, 32, 48); median of placement medians
in core cycles per **probe trip**, not latency or a hardware bound:

| Probe | Linked | Disjoint store |
|---|---:|---:|
| Add checksum then two multiplies | 8.003 | 2.010 |
| Add checksum then zero-high divide | 11.004 | 7.003 |
| Multiply first, add and conditionally subtract | 3.472 | 2.484 |
| Byte store then 4/8/16/32-byte read | 14.004 | 1.001 |
| Byte store then adjacent 32- and 4-byte reads | 14.004 | 1.001 |

Reductions use the low counter byte shifted left 24 bits and an initially
zero checksum. The control redirects the store, so the next addition sees
zero; operand magnitudes can differ, especially relevant to division. The
byte probes move only the store by 64 bytes. `byte-36` denotes two adjacent
reads, not a 36-byte access. Observations include setup inside the loop,
branch and counter costs. Each placement reports the paired ratio and
bootstrap interval under the measured-profile convention.

Six graphs match the product path, five divide, four conditional. The ten
26-instruction bodies have a first adjacent wider read and a second MOVBE
with 18 intervening instructions. The 29-instruction
body removes both overlaps but retains the product recurrence; pre-reduction
also takes the multiplies off the recurrence. Do **not** charge two 14-cycle
penalties, infer a replay delay, or use the adjacent pair as the separated
case. These isolated paths do not establish the full gap. `full_cycles` stays
null pending interaction, delivery, resource and window evidence.

Replay streams 1,536 records and retains at most 32 × 24 pairs. Two reports
matched `09212f167dc044001d33f7bc737de7ea27aeae138d251f5af87be117cdc468c4`
(0.10 s, 23,360 KiB including just). No candidate times or holdouts enter.

## Separated readers v1

`just cost-readers <new-file.json>` replays `../codec-trial-runs/isolated-readers-v1`
without executing archived code. Summary SHA-256
`e2a6892ebed4346e915578157e96f224c34b2ed2ecfbee5c0a9f9c9bde553646`
binds the manifest and raw stream. Keep [generator](readers.py) and
[acquisition](path_run.py) frozen. `python3 -B aot/cost/path_run.py <new-directory>`
prints the transient command; running it requires explicit host approval.
The 208.313 s run released CPUs 3/15. P0 admitted 288/288 cells. All 256
loops checked at 1, 2, 17 and 1,000,001 trips. All 3,072 process pairs clean.

A counter byte store precedes an 8/16/32-byte vector load and a 4-byte
`movbe` at offset 2. Overlap controls move only the store to offset 66.
Spacing pairs move only `movbe`, keeping the other operations in order:
1 vs 18 instructions between store and `movbe`, including the first load.
The 17 additional instructions are either adds on four accumulators independent
of both loads, or the 8+32, 16+32 or 32+8 packed shuffle, output stores,
header and vector checks. Output slots use one guarded region. No checksum,
call or return inside the probe loop. Checks branch to `ud2` on failure.

Median of four placement medians, core cycles per trip, overlap vs disjoint
pairs (offsets 0, 16, 32, 48). Different work rows are not directly paired.

| Work | Second read | Overlap | Disjoint |
|---|---|---:|---:|
| None | adjacent | 14.004 | 1.001 |
| Adds | separated | 16.004–16.005 | 5.002 |
| Packed | adjacent | 31.008 | 4.002 |
| Packed | separated | 31.008 | 4.502 |

In the **direct spacing pairs**, all 12 packed overlap contexts tied. On
disjoint data adjacent won 9/12; offset 16 tied for each width. Adds tied
in all 16 spacing contexts (8/32 bytes × overlap/disjoint × four placements).

**Readiness pairs** use the 8+32 separated path. Both arms multiply the
counter by 3 four times, subtract the counter and mask to three bits. The
result is always zero. Select it instead of an independent zero for one
index: store data via LEA, store address, or second load address. All 12
overlap contexts tied (~32.009 cycles with this extra work). Disjoint store
address delay lost at offsets 16 and 32; the other ten disjoint contexts tied.
The dependency is real; effective issue separation is not measured.

[Report](reader_results.py) lists both arms, per-placement A/B ratios and
paired bootstrap intervals; ties use the original ±3% rule. Bounded replay
retains 128 × 24 pairs and streams 6,144 records (0.15 s, 29,064 KiB).
Two generations matched SHA-256
`97b8ee0b1ab45ba14b1a207e0d190a466fc1c97869dfef26978d7840f8261fc5`.
No per-load penalty, replay mechanism or whole-loop prediction inferred.

## Packed consumer controls v1

`just cost-consumers <new-file.json>` replays `../codec-trial-runs/isolated-consumers-v1`.
Summary SHA-256 `d0a5afffe68ad236706cbbceabe9a5d1253c52d46ee89a6857d3fed47ad78bc8`.
Keep [consumers.py](consumers.py) and the reader acquisition sources frozen.
`python3 -B aot/cost/consumers.py <fresh-directory>` prints the reservation
command; execution requires host approval. The 199.725 s run released CPUs
3/15. P0 admitted 288/288 cells. All 3,072 pairs clean, 256 loops checked
at 1, 2, 17 and 1,000,001 iterations, including the altered output bytes.

A is always the original 8+32 packed reader loop with 18 intervening
instructions before `movbe`; B changes one aspect. Run each comparison
with the counter byte written at offset 2 (overlap) or 66 (disjoint).
Both arms have the same instruction boundaries and 23 retired instructions
per trip. Slots removed from B become one equal-length NOP each. The
dependency controls retain the loads, output traffic, shuffles and checks;
they are diagnostics, **not** equivalent implementations. Redirect controls
alone change load addresses, to offset 194 with the same line displacement.

Median of four placement medians in core cycles/trip. Columns show **B**;
each row has its own paired original. Compare each to its own A, not other
interventions. Original medians were 31.008 overlapping and 4.502 disjoint.

| Intervention | Overlap | Disjoint |
|---|---:|---:|
| Independent qword for first shuffle and XOR reference | 18.005 | 4.502 |
| Independent data for first two output stores | 31.008 | 4.502 |
| Zero instead of first XOR result at vector OR | 22.006 | 4.502 |
| Independent store data and zero at OR | 22.006 | 4.502 |
| NOP first two stores | 31.008 | 4.002 |
| NOP tail two stores | 31.008 | 4.002 |
| NOP four vector stores | 31.008 | 3.924 |
| NOP all five output stores | 31.008 | 3.526 |
| NOP vector branch only | 27.007 | 4.502 |
| NOP header branch only | 31.008 | 4.442 |
| NOP both check branches | 27.007 | 4.457 |
| NOP both comparisons and branches | 23.006 | 4.002 |
| NOP all output stores and both checks | 23.006 | 3.128 |
| Redirect first read only | 14.004 | 4.502 |
| Redirect second read only | 31.008 | 4.502 |
| Redirect both reads | 4.502 | 4.502 |

All four offsets agreed on faster B versus tie in every overlap row. The
first four disjoint dependency controls tied at every offset. Disjoint
header branch removal lost at 16 and tied elsewhere; removing the first or
tail stores or both checks won at three offsets and tied at 16. Report
per-placement intervals, not a pooled significance claim. Removing a branch
can also change fusion and speculation. These measurements cannot price
individual operations or identify the microarchitectural recovery mechanism.

[Replay](reader_results.py) streams 6,144 records, retaining at most 128 × 24
pairs (0.16 s, 29,332 KiB). Two generations matched SHA-256
`82e6a1db2511916c50d32dac4e6bfe939f09872ffbea89be838287eea91e904f`;
the original separated-reader report still reproduced byte for byte.

## Vector dependency depth v1

`just cost-depth <new-file.json>` replays `../codec-trial-runs/isolated-depth-v1`.
Summary SHA-256 `be6c8e8c1676717180932e370ad17e874c0149130de460d9dc35a4c55d5f9227`.
Freeze [depth.py](depth.py) and the path acquisition sources. The command
`python3 -B aot/cost/depth.py <fresh-directory>` only prints the reservation
command; execution requires host approval. The 193.700 s run released CPUs
3/15. P0 admitted 288/288 cells, 2,880/2,880 clean measurement pairs.

Every loop is 108 bytes and 24 instructions. After a counter byte store at
2 (overlap) or 66 (disjoint), load a qword at 2. Execute 16 register XMM
`vpshufb` operations, `vptest`, a never-taken `je` or equal-length NOP,
then a dword `movbe` at 2 and loop control. The first d shuffles form a
chain; the remaining 16−d each read only invariant inputs. The mask rotates
each qword by one byte. At d=0 the test consumes the source directly. In
source pairs, B starts the same chain from a preloaded independent qword
instead of the first read. Branch pairs directly compare JE vs NOP on the
overlapping dependent path. All instruction boundaries checked across 240
loops. Verify the final vector, scalar and guarded region at 1, 2, 17 and
1,000,001 trips. This is a synthetic probe, not the packed round trip.

Core cycles/trip, medians across offsets 0, 16, 32, 48. First two columns
are the direct branch pair; last two are independent arms of source pairs.

| Depth | Loaded + JE | Loaded + NOP | Independent + JE | Independent + NOP |
|---:|---:|---:|---:|---:|
| 0 | 21.006 | 17.004 | 16.004 | 16.004 |
| 1 | 23.006 | 19.006 | 16.004 | 16.004 |
| 2 | 25.007 | 21.006 | 16.004 | 16.004 |
| 4 | 29.007 | 25.019 | 16.004 | 16.004 |
| 8 | 37.009 | 33.008 | 16.004 | 16.004 |
| 16 | 53.013 | 49.012 | 16.004 | 16.004 |

Across all placements the JE minus NOP arm medians differ by 3.985–4.002
cycles. All 24 branch pairs favour NOP; all 48 overlapping source pairs
favour independent. All 48 disjoint source pairs tie under the ±3% rule
(~8.5 cycles through depth 8 and ~9.4 at 16). No direct disjoint branch
pair. Depth points are separate contexts, not paired against one another.
The descriptive `17 + 2d + 4 × branch` matches every overlapping dependent
arm median within 0.023 cycles. This is not a fitted latency, proof of replay,
or a prediction for another stream. The test remains even without a branch;
its flags are then unused. No packed stores or memory-source shuffles here.

[Replay](reader_results.py) streams 5,760 records and holds at most 120 × 24
pairs (0.23 s, 28,580 KiB). Two generations matched SHA-256
`80b8579a61b658626198043d294a696f0edb56719c301da8a00f67fdb8e66e32`.
Reader and consumer reports retained their previous hashes.

## Vector operation transfer v1

`just cost-vector-depth <new-file.json>` replays `../codec-trial-runs/isolated-vector-depth-v1`.
Summary SHA-256 `5644a39bc80d88b8649f79bfe0d675b1fefac9be4abdbaea6f8c3c1b7870e693`.
Keep [vector_depth.py](vector_depth.py) and its acquisition dependencies frozen.
`python3 -B aot/cost/vector_depth.py <fresh-directory>` prints the reservation
command; execution requires host approval. The 260.085 s run released CPUs
3/15. P0 accepted 288/288 cells. All 3,072 process pairs clean. 256 loops
checked at 1, 2, 17 and 1,000,001 trips. No candidate or holdout timings.

Use the preceding overlapping-load sweep at depths 0/1/2/4/8/16. All four
register XMM forms use five-byte VEX3 encodings, verified in the linked
image. Each mixed loop has 16 vector operations, 24 instructions, 108 bytes
and identical instruction boundaries. Remaining slots read invariants.
Arithmetic uses four dwords of 3; XOR is not a zero idiom. Shuffle rotates
bytes within qwords. Test every possible counter byte for a nonzero result.
At each depth pair the never-taken JE with a NOP, keeping VPTEST. At depth
16 also pair the loaded and independent sources with JE. Separately carry
one register accumulator across iterations, pairing 16 and 32 operations
without the memory sequence or vector test. Report cycles per operation
including control overhead, not an isolated hardware latency guarantee.

[Analysis](vector_results.py): median of four placement medians (0/16/32/48).
Slope = (cycles/trip at 16 − cycles/trip at 0) / 16. Depths and opcodes are
separate contexts, not paired. Lag comparison uses the 32-op serialized arm.

| XMM form | Serial 16 / 32 | JE slope | NOP slope | JE at depth 16, loaded / independent |
|---|---:|---:|---:|---:|
| `vpaddd` | 2.001 / 2.001 | 2.0005 | 2.0005 | 53.014 / 16.005 |
| `vpxor` | 2.001 / 2.001 | 2.0005 | 2.0005 | 53.015 / 16.005 |
| `vpshufb` | 2.001 / 2.001 | 2.0005 | 2.0005 | 53.015 / 16.005 |
| `vpmulld` | 3.001 / 3.001 | 2.9941 | 2.9750 | 69.019 / 16.005 |

All 96 branch pairs favoured NOP; all 16 source pairs favoured independent.
But the multiply JE−NOP differences were 3.696, 3.840, 3.995, 3.001, 3.007
and 4.001 cycles in depth order. Its NOP curve missed its endpoint line by
up to 0.825 cycles vs ≤0.013 for the others. A universal two-cycle increment
or four-cycle branch term is not supported. The slope tracks serialized cost
across two observed cost classes; this cannot distinguish recovery mechanisms.

Replay streams 6,144 records with 128 × 24 retained pairs (0.16 s, 29,232 KiB).
Two outputs matched SHA-256 `b8442145f6eb327de476f282458a8965e9098a677938012e1017e4716d98025d`.
The earlier shuffle-only report still reproduced byte for byte.

## Mixed vector composition v1

`just cost-composition <new-file.json>` checks `../codec-trial-runs/vector-depth-v1.json`
and replays `isolated-composition-v1` under the same root. Summary SHA-256
`ccc33058f01aec12e53d0aa312f22fa1f90eb0d5808bb3b5bae713fa1b9a8152`.
Keep [composition.py](composition.py) and its acquisition dependencies frozen.
`python3 -B aot/cost/composition.py <fresh-directory>` previews the reservation;
execution requires explicit host approval. The 243.513 s run released CPUs
3/15. P0 admitted 288/288 cells. One sibling rejection, 3,071/3,072 clean
pairs. All 256 loops checked at 1, 2, 17 and 1,000,001 trips.

Each loop contains the same architectural sequence of eight alternating pairs
of XMM `vpaddd` (A) and `vpmulld` (M) between the overlapping qword read
and VPTEST. Pick the earliest slots spelling the desired path; only those
register operands chain from the read. Other operations read invariants.
Same boundaries, 108 bytes and 24 instructions. Test JE and a two-byte NOP
separately. Before timing, each manifest arm records a prediction from the
prior rounded costs: **17 + 4 × JE + 2 × dependent A + 3 × dependent M**.
No new coefficients. The branch is never taken. Chain length, order and
which slots carry the dependency can vary together; opcode order does not.

| Contrast | JE | NOP |
|---|---|---|
| Six A vs four M or any of ten 3A/2M permutations | 44/44 ties | 33 ties, 11 favour the alternative |
| AAAMM vs MMAAA | 4/4 ties | 4/4 ties |
| All A vs all M at equal depth 4, 5 or 6 | 12/12 favour A | 12/12 favour A |
| AMAM vs AMAMAMAM | 4/4 favour shorter | 4/4 favour shorter |

Each comparison uses the existing paired interval and ±3% rule at offsets
0/16/32/48. Ties are not equality proofs or transitive. For 12-cycle paths,
JE predicted 33 and observed arm medians across offsets were 33.009–33.226.
NOP predicted 29 but six A took 30.012. Four M and MMAAA beat six A at all
four offsets; MAAAM beat it at three. No direct comparison of JE vs NOP here.

[Audit](composition_results.py) first takes the median of repeated arm medians
for each chain, branch setting and offset so the six-add reference does not
dominate. Across 144 such points median absolute percentage error was 0.357%,
maximum 3.949%. Split by mode: JE 0.228% median / 0.704% maximum, NOP 3.028%
/ 3.949%. This is a public transfer check, not holdout validation or evidence
that any particular mechanism accounts for the NOP residuals.

Replay streams 6,144 records and retains at most 128 × 24 pairs. Two reports
matched SHA-256 `00cc9be4e7d2b6f7d2fb96de2cc5b6ef06d214cdcc4de25b3faa98025ca43105`.
The vector-depth parent reproduced byte for byte.

## Dependent slot placement v1

`just cost-slots <new-file.json>` replays `../codec-trial-runs/isolated-slot-paths-v1`.
Summary SHA-256 `52df685100ef2e827677524f2d52cb18664759d1cfb288e1076365b3ed6407d9`.
Freeze [slot_paths.py](slot_paths.py), [vector_image.py](vector_image.py) and
their acquisition dependencies. `python3 -B aot/cost/slot_paths.py <fresh-directory>`
previews the reservation command; execution requires explicit host approval.
The 236.746 s run released CPUs 3/15. P0 accepted 288/288 cells. All 3,072
pairs clean. All 256 loops checked at 1, 2, 17 and 1,000,001 iterations.

Reuse the composition stream, inputs and prediction. Every pair computes the
same vector and scalar result. Vary register operands, never opcode order or
instruction boundaries (24 instructions, 108 bytes). Slots 0–15 alternate A
(`vpaddd`) and M (`vpmulld`). Starting from the earliest possible embedding,
move just the last operation to its latest slot, then the interior operations
to their latest slots, then the first. Separately compare earliest vs latest
for the whole chain. Each contrast is independently paired; do not sum shifts.
The two mixed chains sample opposite sides of the previous NOP residual.

With JE all 64 comparisons tied under the paired ±3% rule. With NOP, 45/64
tied. NOP cycles/trip below are medians across four placements in each direct
A/B contrast, not a comparison between different chains:

| Chain | Last only | Interior only | First only | Whole |
|---|---:|---:|---:|---:|
| AAAAAA | 30.012→30.010 | 30.010→29.258 | 29.249→30.009 | 30.012→30.009 |
| MMMM | 29.007→29.007 | 29.007→29.007 | 29.008→29.008 | 29.007→29.008 |
| MMAAA | 29.089→30.038 | 30.038→29.120 | 29.119→30.008 | 29.089→30.008 |
| MAMAA | 30.097→30.013 | 30.013→29.031 | 29.031→30.008 | 30.081→30.008 |

MMAAA: moving the last operation lost at four offsets, moving the interior
won at four and moving the whole chain lost at three. MAMAA: moving the
interior won at four and moving the first lost at four. Other NOP contrasts
tied. For MAMAA, `1,2,3,4,14` → `1,10,11,12,14` holds both endpoints fixed.
This rules out an endpoints-only explanation for that difference. Slot
position is architectural order, not measured issue time or a port assignment.

Replay streams 6,144 records, retaining at most 128 × 24 pairs (0.15 s,
28,904 KiB). Two generations matched SHA-256
`70fa1c413f96ff378da1e710c5361d3f3f49ab0a44887400d6294b51f426bb56`.
The composition report still reproduced byte for byte.

## Single interior moves v1

`just cost-interior <new-file.json>` replays `../codec-trial-runs/isolated-interior-v1`.
Summary SHA-256 `992948d56d60ec83dcd809125c80aafecea825c80aca9fc96795584fd2aa49df`.
Keep [interior.py](interior.py) and the slot image dependencies frozen.
`python3 -B aot/cost/interior.py <fresh-directory>` previews the reservation;
execution requires explicit host approval. The 238.033 s run released CPUs
3/15. P0 admitted 288/288 cells. All 3,072 pairs clean. All 256 loops checked
at 1, 2, 17 and 1,000,001 trips.

The alternating stream is unchanged. Number its 16 vector slots from zero.
Hold the first multiply at 1 and final add at 14. Move one of the three
interior operations per pair, swapping register roles with independent work
of the same opcode. Verify both changed slots, equal output and identical
instruction boundaries. For each chain sweep the fourth operation first,
then the third, then the second, retaining each latest slot for the next
sweep. Compare each legal later position directly to the earliest with those
neighbours, not to its preceding position. This covers one route through the
joint space, not all combinations. Repeat the extreme moves with JE.

NOP results, core cycles/trip. Brackets identify the moving slot. First value
is the range of baseline medians across contrasts; the rest are individual
alternative medians across offsets 0/16/32/48.

| Chain | Slots | Baseline | Later positions and medians |
|---|---|---:|---|
| MMAAA | 1,3,4,[6],14 | 30.036–30.037 | 8:30.010, 10:30.010, 12:29.064 |
| MMAAA | 1,3,[4],12,14 | 29.061–29.068 | 6:29.090, 8:29.073, 10:29.123 |
| MMAAA | 1,[3],10,12,14 | 29.120–29.123 | 5:30.011, 7:30.009, 9:29.128 |
| MAMAA | 1,2,3,[4],14 | 30.014–30.015 | 6:30.061, 8:30.008, 10:30.008, 12:29.099 |
| MAMAA | 1,2,[3],12,14 | 29.100–29.102 | 5:30.012, 7:30.008, 9:30.012, 11:30.014 |
| MAMAA | 1,[2],11,12,14 | 30.013–30.014 | 4:30.009, 6:30.009, 8:30.009, 10:29.033 |

All 24 JE contexts tied. Of 104 NOP contexts, 12 favoured later, 15 earlier,
77 tied. Later won all four offsets for each penultimate move to 12 and for
MAMAA's second operation moving to 10. Earlier won 15/16 on MAMAA's middle
multiply (slot 7 at offset 48 touched the tie band). All 20 additional middle
contrasts with shifted neighbours tied. Keep the ±3% rule: e.g. MMAAA's
3→5 shift is close to a cycle yet falls inside it. No issue-time inference.

Replay streams 6,144 records, holding 128 × 24 pairs (0.15 s, 29,008 KiB).
Two reports matched SHA-256 `8288ff7736753a9938566a958512cf7935050fc08399a86eeb076a1c15926651`.
The previous slot report reproduced byte for byte.

## Pair spacing v1

`just cost-spacing <new-file.json>` replays `../codec-trial-runs/isolated-spacing-v1`.
Summary SHA-256 `2fc7076415e388c441f1585cb15cfb9b48647c3d89e336b2fdbd6ff26799c4c1`.
Keep [spacing.py](spacing.py) and acquisition dependencies frozen. Running
`python3 -B aot/cost/spacing.py <fresh-directory>` previews the reservation;
execution requires host approval. The 244.755 s run released CPUs 3/15.
P0 admitted 288/288 cells. Sibling activity excluded context 39 repetition 7:
3,071/3,072 pairs clean. All 256 loops checked at 1, 2, 17 and 1,000,001 trips.

NOP only. MAMAA occupies `1,a,m,t,14` in the alternating stream, with
`t` (penultimate add) at 10 or 12. Use the same ten legal `(a,m)` pairs
for both tails: even a from 2 to 8, odd m from 3 to 9, a < m. Translate
pairs with fixed internal distance or widen the gap at fixed a or fixed m.
Each arm executes 24 instructions in 108 bytes; only register roles vary.

| Comparison | t=10 | t=12 |
|---|---|---|
| Translate adjacent (2,3) to (4,5), (6,7) or (8,9) | 12 ties | 11 favour (2,3), 1 tie |
| Keep a=2, move m=3 to 5, 7 or 9 | 12 ties | 9 favour (2,3), 3 ties |
| Other contrasts | 40 ties | 40 ties |

Only `1,2,3,12,14` in this grid had arm medians around 29.10 cycles/trip
(29.097–29.105); the other 19 layouts ranged from 30.008 to 30.015.
All 24 contexts involving that layout show the ~0.91-cycle separation.
Four (17, 23, 54, 87) have upper paired interval endpoints just above 0.97
and count as ties by the existing rule. The repeated reference is always
arm A, with alternating run order but lower code address. Do not treat
repeated contrasts as independent layout discoveries. Tail 10 vs 12 is a
cross-context observation, not directly paired. No JE or candidate timing.

**Independent verification (Claude and Antigravity).** Both inspected the
linked image listing and recomputed raw statistics independently, finding
adjacency insufficient. Claude checked the fast-arm indices and all 128
median ratios, comparing the 64 tail-12 contexts to the report. Antigravity
checked all 256 operand paths and reproduced all 128 per-context arm medians,
ratios and sample counts, and all 32 row medians. Neither independently
regenerated the bootstrap intervals or repeated hardware acquisition. Both
flagged the missing `(10,11)` case and the changing outside gaps. Do not
infer a necessary placement or intra-trip mechanism from batch means.
Antigravity also noted that pinning the archive did not explicitly validate
reservation fields. Replay now checks the archived unit, affinity, exclusive
partition and all other CPU masks against the isolated Ryzen contract.

Replay streams 6,144 records, retaining at most 128 × 24 pairs (0.19 s,
28,696 KiB). Two reports matched SHA-256
`1fc84bdf3bcec7d46dff753a402733a525566acc2bc187448f6a47c46b23e001`.

## Counterbalanced endpoints v1

`just cost-endpoints <new-file.json>` replays `../codec-trial-runs/isolated-endpoints-v1`.
Summary SHA-256 `826e1eb0212069a8ce7e488dc4e7d0282cef1b63e6e2d4c8410b91df3ed3c7bf`.
Freeze [endpoints.py](endpoints.py) and its acquisition dependencies. Running
`python3 -B aot/cost/endpoints.py <fresh-directory>` previews the reservation;
execution requires approval. CPUs 3/15 released after 247.450 s. Clock controls
288/288 clean; one sibling rejection in context 54, 3,071/3,072 pairs retained.

Same NOP MAMAA stream, 108 bytes and 24 instructions. Each of 16 contrasts
runs at four offsets, with both lower/higher code-address assignments in
separate copies, on top of alternating execution order. This tests arm bias,
not identical absolute addresses. All 64 matched decisions reversed or tied
as appropriate (32 A, 32 B, 64 ties across 128 contexts).

| Change (zero-based dependent slots) | Core cycles/trip, rounded | Decisions across both assignments |
|---|---|---|
| `1,2,3,12,14` vs `1,10,11,12,14` | 29.10 vs 29.03 | 8 ties |
| Late layout: second slot 10→2 | 29.03→30.02 | 8 favour 10 |
| `1,2,3,10,14`: penultimate 10→12 | 30.01→29.10 | 8 favour 12 |
| Same move with `(4,5)`, `(6,7)` or `(8,9)` inside | 30.01→30.01 | 24 ties |
| Last 14→12 with penultimate 10, all four prefixes | 30.01→30.01 | 32 ties |
| Late layout: first 1→3/5/7/9 | 29.03→30.01 | 32 favour 1 |
| Early head `(1,2,3)`→`(3,4,5)` | 29.10→30.01 | 8 favour original |
| Late tail `(10,11,12,14)`→`(8,9,10,12)` | 29.03→30.01 | 8 favour original |

Across the slot, interior, spacing and endpoint reports, only two of 38 distinct
NOP MAMAA layouts had row medians below 29.5 (descriptive split, not the
paired decision rule). Both put eight independent instructions between a
multiply and its dependent add. Of 126 legal embeddings, only these two can
do that; see [enumeration](test_endpoints.py). This post-hoc pattern cannot
separate distance from boundary placement. No JE or candidate timing here.

Replay streams 6,144 records with at most 128 × 24 pairs retained (0.64 s,
29,360 KiB). Two reports matched SHA-256
`72c8d0271135761e84e71d29dba08fdeab0a7610431296c8a421fc1d9cf88f23`.
The spacing report reproduced byte for byte.

## Eighteen-slot distance v1

`just cost-distance <new-file.json>` replays `../codec-trial-runs/isolated-distance-v1`.
Summary SHA-256 `13ef7ae602697cab9ae3721018917778607a0fcca3b27ddf4ff89718ecb305bf`.
Freeze [distance.py](distance.py) and acquisition dependencies. Running
`python3 -B aot/cost/distance.py <fresh-directory>` previews the reservation;
execution requires approval. CPUs 3/15 released after 250.543 s. Clock controls
had no rejections; sibling activity excluded one pair each in contexts 23 and
123. Retained 3,070/3,072 pairs.

NOP MAMAA, nine alternating add/multiply pairs, 118 bytes and 26 instructions
per trip. For each M→A edge, compare slot distance 9 against 7 and 11 by
moving only the producer or only the consumer. Also translate the edge alone,
translate the entire prior layout, or shift the suffix starting at or after
the consumer. Four offsets × both address assignments × 16 contrasts.
The inherited 29-cycle prediction is unchanged, not refit to the longer loop.

**All 128 contexts tied under the existing paired ±3% rule.** Ranges below
are observed arm medians in core cycles/trip across all copies of each layout,
not confidence intervals. Distance 11 is the shared endpoint of each edge's
two sweeps. Distances 7 and 11 were each paired with 9, not with one another.

| Edge and fixed slot | Distance 7 | Distance 9 | Distance 11 |
|---|---:|---:|---:|
| First M at 1 | 29.880–29.921 | 29.072–29.095 | 29.094–29.125 |
| First A at 12 | 29.746–29.786 | 29.200–29.235 | 29.094–29.125 |
| Second M at 3 | 29.090–29.113 | 29.172–29.269 | 29.130–29.225 |
| Second A at 14 | 30.012–30.027 | 29.129–29.137 | 29.130–29.225 |

Translating the entire chain by two slots kept both prior shapes below 29.27.
The second-edge distance-seven layouts `1,2,3,10,16` and `1,2,7,14,16` are
not directly paired. Compare these next with the intermediate `1,2,5,12,16`
and one-slot-variable controls. Translation changes both neighbouring gaps;
the data do not identify a scheduling threshold or validate a ranking rule.

Replay streams 6,144 records with at most 128 × 24 pairs retained (0.19 s,
29,356 KiB). Two reports matched SHA-256
`3b5b59cd93f1c5bbe677168eb80662e02ec6fa98675930cb15bca2f2c27e270a`.
The endpoint report reproduced byte for byte.

## Crossed placement and consumer controls v1

`just cost-crossed <fresh-prefix>` creates `-grid.json` and `-controls.json`
from `../codec-trial-runs/isolated-crossed-v1`. [Batch acquisition](crossed_run.py)
previews one bounded reservation for both images when given a fresh directory;
execution requires host approval. Keep [crossed.py](crossed.py),
[interventions.py](interventions.py) and their acquisition dependencies frozen.
CPUs 3/15 released after 472.860 s. Both clocks qualified without rejections;
6,144/6,144 clean pairs total. Each image has 256 loops, 118 bytes and 26
instructions per trip. Check loop offsets 0/16/32/48 and both arm assignments.

| Image | Summary SHA-256 | Report SHA-256 (two identical replays) |
|---|---|---|
| crossed-v1 | `5ce5683be7ffed91ac1ab1a227dc25ede0dfa6e863d3b5190560a82c1a17178d` | `04b80ef501c3112e3b2fe58221d53fd27ad9f03c456a6e7be51e1498905164e5` |
| interventions-v1 | `fde27fa50435a62cca10fefd15d31a4c9f3f0bb973ed07d53c799d55e6f784d8` | `2805b9f906d02fe23b64edd6e5fae083f73e21ec8855e24771e9c979e4669e93` |

**Grid.** NOP MAMAA at `1,2,m,a,16` in the 18-slot alternating stream.
Median of all context arm medians in cycles/trip, not independent samples.
Bold diagonal: the same seven-slot M→A distance.

| m \\ a | 10 | 12 | 14 |
|---|---:|---:|---:|
| 3 | **29.093** | 29.227 | 29.178 |
| 5 | 30.012 | **29.985** | 29.130 |
| 7 | 30.015 | 29.890 | **30.014** |

Moving only the multiply 3→5 cost 0.906–0.924 cycles at add 10 but
*saved* 0.030–0.092 at add 14 (the latter all ties). Moving only the add
12→14 at multiply 5 saved 0.845–0.859, yet all eight tied. Neither a
constant position tax nor a distance-only rule captures this grid.

**Controls.** Late `(7,14)` minus early `(3,10)` or adjacent control `(5,14)`.
Ranges are differences of arm medians across eight contexts, not bootstrap
intervals. Wins use the original paired ratio interval and ±3% band; the
remaining contexts tied, none favoured late. The 3% band on A/B is not
reciprocal: reversing near-threshold arms can change a win to a tie. Never
pool the repeated placements into a new significance test.

| Intervention | Late − early | Early wins / 8 | Late − adjacent | Adjacent wins / 8 |
|---|---:|---:|---:|---:|
| Base, grid | .913–.942 | 5 | .872–.884 | 2 |
| Base, second image | .920–.936 | 8 | .875–.901 | 2 |
| JE consumes VPTEST | .068–.093 | 0 | .022–.057 | 0 |
| VPTEST reads invariant | −.021 to −.006 | 0 | −.029 to −.015 | 0 |
| Vector load disjoint | <.001 absolute | 0 | <.001 absolute | 0 |
| Scalar load disjoint | .918–.941 | 7 | .881–.904 | 4 |
| Common filler adds | .948–.993 | 8 | .887–.948 | 6 |
| Common filler multiplies | .821–.846 | 0 | .848–.857 | 0 |
| Rotate chain destinations | .906–.931 | 6 | .879–.892 | 3 |

Only nine always-independent positions change in filler controls. Opcode
order matches within every pair. Across modes compare effects descriptively,
not as paired measurements. JE is never taken (upper zero lanes become 15);
it raises both totals to ~33, not a speedup. Independent VPTEST leaves the
chain live at exit. Disjoint controls change one address, not store or trip
count. No hardware event here identifies replay or issue time.

**Stop decision.** Every absolute within-context difference of arm medians
was below one cycle (max 0.99323). That is not a bound on unseen layouts.
Design 90 §6 already keeps one-cycle K=1 alternatives unresolved. All 15
linked public SmallArray callers have VPTEST→ZF→JNE, not the NOP consumer;
see [graph assertions](test_dependencies.py). Do not add a slot correction,
prune by this signal, or pursue finer NOP sweeps for these callers. Keep
actual consumers in the graph and measure close candidates end to end.

## Full round-trip transfer v1

`just cost-roundtrip <fresh-file.json>` regenerates the frozen estimates and
replays `../codec-trial-runs/isolated-roundtrip-v1` against the original public
listings and calibration evidence. No participant executable or holdout is run.
This is a **diagnostic transfer test on known examples**, not the finite-window
predictor, a bound, or the §7 validation gate.

**Before timing.** [Freeze](roundtrip_model.py) the 15 bounds-v1 success
graphs and the synthesis graph's estimates, 120 unordered pairs, one-cycle
abstention margin, environment and inputs. The prediction JSON SHA-256 was
`6879acc53bf4c6743dcdbcd6841c669bebc73bb4db04ed0b7d27aafd2288d199`.
The manifest also pins the model source. No final kernel times used for fitting.
Historical rankings were known. The other eight corpus IDs lack these operand
contracts; report them separately, not as ties.

- Delivery proxy: total linked retired instructions including ten caller
  instructions divided by the highest observed public training IPC (7.094).
  This is neither a dispatch width nor a physical bound.
- Checksum proxy: match the carried path to the [mixed probes](#mixed-path-observations-v1).
  The synthesis conditional variant changes destination register and interleaves
  independent work. Check its carried slice explicitly.
- Packed proxy: require the wider overlapping load to reach the vector test
  and flag consumer. Use the separated packed reader median for the first
  width, once. The 32+16 and 32+32 cases extrapolate from 32+8. Register
  reconstruction uses the disjoint 8+32 control, not an exact implementation.
- Combined estimate: maximum of these three proxies, not their sum. Compare
  removing either measured path and the prior fitted count/overlap null A
  (wire overlaps only). None of these is the checked resource-floor null B.

**Measurement.** [Generated replicas](roundtrip.py) use the bounds grammar
and an independently transcribed 34-op comparator. Check every linked success
instruction, operand, length, constant, branch target and caller/body offsets
8/0 modulo 64 against the pinned paths, allowing relocation and local failure
traps. This is a fresh instrumented image, not the judge ELF. Each candidate
has one address across pairings. The timed batch includes fixed setup once,
then 1,000,001 descending calls with aligned wire, values, output and checksum,
including the real materialization and comparison. Validate the entire page
and checksum via a closed-form oracle, plus short checks at 1, 2 and 17 trips.
No allocation in the native loop. Preview with `python3 -B aot/cost/roundtrip.py
<fresh-directory>`; reservation requires approval. Keep the acquisition and
model sources frozen. CPUs released after 215.807 s, no clock rejections,
2,880/2,880 clean pairs (24 per comparison). Summary SHA-256
`ec248713a898112956e1b6d6cb5858f12d44d2492e7986995270e42b0f940f8a`.

**Results.** Core cycles per complete round trip. Each ID contributes the
median of its 15 arm medians. Ranges span IDs, not confidence intervals.

| Body instructions | IDs | Combined | Measured | Median absolute % error |
|---|---:|---:|---:|---:|
| 26 | 10 | 31.008 | 33.009–33.010 | 6.06 |
| 29 | 1 | 8.003 | 8.004 | 0.014 |
| 32 | 2 | 5.921 | 6.077–6.105 | 2.80 |
| 33 | 2 | 6.062 | 6.003–6.305 | 2.41 |
| 34 | 1 | 6.203 | 6.003 | 3.32 |

| Diagnostic | Median APE | Correct / wrong / abstain on 66 resolved | Called on 54 ties |
|---|---:|---:|---:|
| Fewer instructions (equal counts abstain) | — | 0 / 65 / 1 | 8 |
| Null A | 36.34% | 60 / 5 / 1 | 0 |
| Carry + delivery | 66.66% | 60 / 0 / 6 | 25 |
| Packed + delivery | 6.06% | 60 / 0 / 6 | 0 |
| Combined | 6.06% | 65 / 0 / 1 | 0 |

Ten near-identical slow cases dominate pooled error. The checksum term fixes
the 29-op estimate (31.32% error without it) and resolves its five comparisons
against 32–34. All 45 pairs within 26 tied. The only missed decision was
`early-clean-direct` vs `register` (both 33), median ratio 1.0473, paired
95% interval [1.0333, 1.0671]. `early` and `early-direct` share one archived
binary; retain both identities but do not count pairings as independent tests.
The ~2-cycle residual on 26 is unexplained. Do not fit an extra constant or
claim that calls alone caused it. Replay [scores](roundtrip_results.py) matched
SHA-256 `9b2223400bc55079c7a0f6be6b7ba0fb7fa15c35cecab7608f0054790e6881b8`.

## Offline native selection v1

The original independent oracle (`just aot-witness <fresh-directory> [dependency|count|both]`) generates actual
`entry.S` files and a `selection.json` report per model. `both` verifies once
and writes `dependency/` and `count/`. Requires the Linux sandbox and pinned
GCC from the trial; dependency scoring additionally needs the public Ryzen
calibration archives. No privileged reservation, participant binaries,
private seeds or timing-based selection. No runtime integration.

- [Generator and verifier](optimize.py): 48 legal alternatives from the
  [hand-built IR](#hand-built-packed-ir). Three measured two-block layouts × two masks ×
  three checksum reductions × two cleanup choices, with a second prefix
  strategy only on 8+32. Compile each separately in the sandbox, check linked
  constants and the caller/body graph, run the original independent ABI judge
  on that executable and discard its timings. A failure aborts the run.
- [Evaluation and policy](selection.py): a scorer consumes a verified graph
  read-only and returns a positive estimate and bottleneck or explicit
  unsupported reason. Units and version travel with the report. All models
  share one verification pass. At most 64 candidates and 40 body instructions;
  one graph and binary at a time, bounded records per scorer, then sort by
  estimate and stable ID. Keep the inclusive margin relative to the best,
  not a chain of ties. Unknowns stay separate for measurement. Emit every
  verified source, not just the shortlist. No pruning or claimed winner.
- [Dependency model](path_score.py): the graph adapter recognizes only the
  verified two-block family. The profile is built once from public probe
  evidence, not candidate measurements. The scorer reproduces all 16 frozen
  whole-loop estimates. Its one-cycle band is a policy, not a confidence
  interval. Count uses zero margin in instructions. New scorers do not need
  changes to enumeration, ABI checking, selection or assembly emission.

On the full domain, both models produced identical source and binary hashes
for each key. Separate and joint runs emitted identical respective reports.
Dependency scoring kept four 8+32 reconstruction/early-reduction alternatives
(5.921–6.203 estimated cycles). Count kept six 26-op bodies (36 with caller).
Matching archived binary hashes **after** selection: three of the four had
prior replica measurements around 6.00–6.31 cycles; all six count picks were
~33.01. The register-mask plus cleanup combination has no such measurement.
Do not infer an end-to-end speedup, generalization, or a winner among four.
Standalone dependency run including 48 sandbox builds and judges: 27.48 s,
30,180 KiB peak RSS. Under contention the joint run took 69.99 s, 30,560 KiB;
this diagnostic workflow is not the budgeted production search in design 90.

## Hand-built packed IR

`just aot-witness <fresh-directory> both` starts from a [scalar program](packed_ir.py),
not a list of layouts or a call to the old bounds generator. One byte update,
BE32 reads into native slots, a BE16 header and BE32 writes, a full equality
exit and a guarded modular accumulation describe the observable operations.
The entry contract supplies exact extents, disjoint buffers, a positive u32
counter and a reduced checksum. On mismatch, materialized writes remain visible
but the checksum stays unchanged. The Python executor is a test oracle only.

1. [Legalization](packed_lower.py) checks single definitions, uses, coverage,
   guard order and matching lane mappings. It tries each leading vector width
   with the narrowest fitting right-aligned suffix. Disjoint regions and
   identical writes justify duplicate lanes. An eight-byte prefix may use a
   shifted load only when the extra byte exists and the patched first word
   also feeds the checksum. Reciprocal reductions require the integer error
   inequality over the *actual* input range; division remains available.
2. [Vector selection and allocation](packed_vectors.py) assign virtual values
   for the original, shuffled, reconstructed and compared lanes. Last uses
   release a shared XMM/YMM register; unsupported spills fail explicitly.
   [SysV emission](packed_x64.py) uses fixed ABI and implicit scalar registers,
   reusing RDX only after the final output store. The comparison precedes the
   checksum update. Scalar callable helpers remain in the witness scaffold.
3. The selector and both scorers are unchanged downstream. The ten-word run
   reproduced both pre-IR reports byte-for-byte, including 48 source and linked
   binary hashes. A source-domain digest guards that parity without requiring
   the archived reports. No throughput improvement is claimed for identical code.

The lowerer supports 1–16 contiguous words in at most two blocks. The judge
and calibrated scoring adapter still target the original ten-word contract.
Separate sandbox fixtures exercise 1, 3 and 16 words, alternate byte positions,
checksum slots, moduli and mismatch exits. The ten-word oracle is checked against
unchanged `bench/small_array.lua` when the CLI is built. This hand-built path
remains the reference for [source specialization](#source-specialization).
The assembler is for offline witnesses, not a production backend.

## Direct native emission

```sh
just aot-test
just aot-direct <fresh-directory> both        # rank, emit and audit all images
just aot-direct-check <fresh-directory>      # additionally compare every assembly witness
just aot-direct-bench <fresh-file.json> 3    # post-selection, pinned, no CPU reservation
```

The native path needs Linux x86-64 with AVX2 and MOVBE and Zig 0.17.0.
Only independent verification and matched-caller benchmarking use GNU objdump
and the sandboxed GCC judge. `aot-witness` retains the assembly oracle. Only
replaying the calibration oracle needs the public probe archive. The following
protocol and disassembly notes describe the verification harness, not compilation.

- [Plan handoff](direct.py) sends `AOT1`, a one-byte batch size (1–64), then
  11 bytes per plan: word count, first/last widths (zero last for one block),
  patch and checksum offsets, rebuild/register-mask/cleanup bits, reduction
  ordinal and little-endian u32 modulus. [Zig](../packed_native.zig) checks
  bounds, cover, shifted reads and arithmetic legality before lowering. No
  external machine code is accepted. The protocol is internal, not a file ABI.
- [Machine values](../machine.zig) carry register bank, precolor and preference.
  Last-use allocation handles destructive ties, implicit clobbers and shared
  XMM/YMM names, rejecting spills. This is straight-line allocation, not a
  scheduler: flags and ABI memory bases are implicit. The packed lowerer must
  finish output stores before defining RDX. [Encoding](../machine_x64.zig)
  extends the existing x64 assembler with VEX forms and a local constant pool.
- The [exporter](../../aot_direct.zig) maps through `mapExecutable`, executes
  2,048 deterministic scalar-oracle cases per plan (including mismatch writes
  and red zones), then returns three little-endian u16s (entry, end, image
  size) and the bytes. Map `round_trip.bin` **as a whole**, 64-byte aligned:
  entry at 64, failure at 33, constants in the final 48 bytes. The report hash
  covers this image, not a judge ELF. Exact extents, disjointness and a reduced
  checksum remain caller obligations. Guard-page tests cover both buffer ends.
- Decode the actual success bytes, adding the modeled ten-op judge caller and
  normalizing pool addresses to the calibrated IDs. Comparison checks caller
  and body encodings modulo resolved CALL and pool displacements, dependencies
  and invariants. Both scorers kept the same shortlists. The 48-image direct
  run took 1.28 s and 31,060 KiB peak RSS including validation, decoding and
  both reports. This is offline tool time, not a JIT compilation budget.

### Matched-caller check

[Benchmark](direct_bench.py): link the Zig bytes including the pool into the
judge scaffold, verify the bytes, failure stub, entry address and timed caller,
then alternate arm order for eight matched seeds on Ryzen 9900X CPU 3. Each
entry below is median [min, max] across eight process medians of 13 batches,
ns/trip. Both layouts use 8+32, memory mask, no cleanup. The 135-byte reload
body represents a count pick; the 160-byte rebuild body a dependency pick.

| rounds | layout | direct Zig | assembly witness |
|---:|---|---:|---:|
| 50,000 | reload/direct | 6.339 [6.319,6.380] | 6.343 [6.317,6.696] |
| 50,000 | rebuild/early | 1.160 [1.159,1.162] | 1.161 [1.157,1.163] |
| 1,000,000 | reload/direct | 6.381 [6.360,6.389] | 6.385 [6.368,6.498] |
| 1,000,000 | rebuild/early | 1.175 [1.172,1.187] | 1.173 [1.171,1.188] |

Raw `../codec-trial-runs/direct-bench-v1.json`; v2 adds host, tool hashes,
seeds and object metadata. The repeat under contention widened the million-trip
rebuild ranges to 1.507–2.275 and 1.904–2.244 respectively. Neither run was
isolated. No small speed difference is resolved. These are two already-known
layouts, not a calibration, holdout test or end-to-end language comparison.

## Source specialization

```sh
just aot-source-test
just aot-source bench/small_array.lua 50000 <fresh-directory> both
```

`aot-source-test` runs the Mahina harness with no Python. It uses the shared
[JSON reader](../../tools/json.mah), `proc.run`, `mktemp`, `fd`, `test`,
`sha256sum` and `objdump`. Compiler children get an empty `PATH`. The
[protocol fixtures](source_protocol.mah) request verification of all plans at
1, 3, 10 and 16 words and compare the first and last against tier 0.
`cost-test` runs this gate before the remaining legacy Python tests.

This compiles a **closed chunk under the standard CLI bindings** with argument
1 supplied as a positive decimal u32. Setup is evaluated once at compile time.
The runtime counter is *not* constant-folded. The observable result is one
printed integer, returned as `frontend.result` in each selection report. No
source annotations, filename checks, VM table pointers or trace observations.
This is not a general replacement for `mahina`, an ELF writer or a live JIT.

1. The [partial evaluator](../source_eval.zig) uses Mahina's parser and compiler
   to reject malformed chunks, including errors in unreachable code. It evaluates
   concrete initializers and assertions, respects lexical capture by cell,
   resolves local helpers, tracks dense table identity and honors short circuit
   evaluation. Only known builtins are available. External effects, dynamic
   conditions without a proof, or unsupported operations stop compilation.
2. [Packed effects](../source_packed.zig) specializes a final countdown feeding a
   single output cell. Freeze other bindings, including captured cells. Analyze
   one iteration with a symbolic counter and reduced carry. The first byte
   update establishes the wire identity. Its initial bytes and BE16 count must
   be valid, its header immutable, and the only payload change a low byte.
   Treat **all** payload reads as arbitrary byte lanes, not their initial data.
   Track base-256 digit provenance through multiply/add, exact binary64 division
   by powers of two followed by floor, integer division and remainder. Four
   ordered bytes fit u32; adding a reduced u32 carry stays below 2^33.
3. Destination tables must be distinct, fixed-length and completely overwritten
   before any use of their old contents. Prove the header and all output bytes
   identical and the guarded sum reduced again. These facts are inductive:
   neither an arbitrary new counter nor another iteration breaks them. The
   source error arm is unreachable. The backend retains its comparison; a
   native rejection is a hard error, never a replay after visible writes.
4. The compiler owns three private buffers. The two destinations need no
   initial copy; their *writes*, not zero-filled initializers, justify their
   widths. [Executable.run](../compiler.zig) starts a fresh countdown over the
   already mapped body, with no allocation per iteration. The independent
   RUN1 protocol remains available for differential tests only.
   The price model still describes the judge caller, **not** this runner.
   Execute the first shortlisted plan per scorer; no shortlist means no run.
   The dependency profile abstains outside its calibrated shape. Count works
   across 1–16 words. There is no silent fallback between models.

Budgets: 32 KiB source, 12 nested calls, 16,384 captured binding slots, 50,000
analysis steps, 66 dense lanes or inner iterations, 64 alternatives and 40 body
instructions. Analysis does not scale with the outer trip count. Execution is
linear in trips, constant space. Both Zig tools are cached by `zig build aot-tools`.

On unchanged source: 3,024 analysis steps → 24 scalar effects → the same 48
image hashes, estimates and rankings as `direct-v2` for both models. Both picks
and tier 0 returned **981878781** at 50,000 and **20553769** at 1,000,000 trips.
See `../codec-trial-runs/source-v2` and `source-million-v1`. These checks are
not language speed measurements. [Tests](test_source.mah) change identifiers,
control structure, widths, arithmetic spelling, payload, patch, initial carry,
checksum slot and modulus; they also invalidate storage, arithmetic, binding,
control-flow and entry assumptions. Generalization beyond this family is open.

## In-process Zig compiler

`just aot-run bench/small_array.lua 50000` compiles and executes without a
report. The [driver](../../aot_compile.zig) reads the source once; the
[compiler](../compiler.zig) accepts source in memory and returns an owning
executable. No AST serialization, archive replay, subprocesses, external
disassembler, per-candidate executable mappings or verification runs on this
path. The compiler uses the existing native mapping and unwind registry.

- [Scalar effects](../packed_ir.zig) and [legalization](../packed_lower.zig)
  check region ownership, full materialization, extraction order, shifted
  reads and reciprocal bounds before pricing. The candidate budget is fixed.
- Each legal plan gets physical registers and a [machine graph](../machine_graph.zig).
  The graph models the judge caller and tracks reaching definitions byte by
  byte, including implicit operands, XMM/YMM overlap and loop-carried bytes.
  Each search reuses 64 KiB of stack scratch for graph storage, plus bounded
  construction and ranking buffers. No heap allocation per candidate. Work is
  linear in the byte accesses in each period, plus sorting at most 64 indices.
- [Selection](../selection.zig) accepts a scorer callback, model, profile and
  optional margin. A null estimate is unsupported, never a slow candidate.
  The default [profile](../score.zig) is precomputed from the pinned public
  calibration archive. Exact ties break by stable name. The inclusive band
  is relative to the best, not the previous record. No score proves legality.
- `aot-source` exports a v2 report per requested model, with all estimates but
  only the selected image. Unemitted candidates have null binary fields. If
  every candidate is unsupported the report records that, with no result or
  image. The in-process API and `aot-run` return `UnsupportedModel` instead.
- `aot-select` (alias `aot-direct`) starts at hand-built IR and deliberately
  emits and verifies *all* images. `aot-direct-check` compares every image
  against independent assembly and checks both rankings, estimates, bottlenecks,
  shortlists and profile identity. Python under `cost/` is harness code only.
- `just aot-compile-bench [source] [model] [cpu]` times 101 fresh compilations
  in one process (ReleaseSafe, monotonic wall clock). This includes parsing,
  validation, specialization, ranking, emission and mapping, and excludes file
  reads, reporting, execution and destruction. Each sample's result is checked
  outside the timed interval. There are no timing thresholds in tests.
Compilation measurements (2026-12-25, CPU 3, 101 samples per row):

| Input | Model | Plans | First | Median | p95 |
| --- | --- | ---: | ---: | ---: | ---: |
| Unchanged SmallArray | dependency | 48 | 728 µs | 351 µs | 486 µs |
| Unchanged SmallArray | count | 48 | 364 µs | 333 µs | 362 µs |
| 16 words, padded to 32 KiB | count | 12 | 553 µs | 143 µs | 202 µs |

The last case exercises the input and lane limits, not the largest search:
it has two full vectors, payload 1…16 and no setup self-tests. All three
returned 625103884 at 257 trips. The earlier Python driver took 607 ms
(dependency) and 325 ms (count) median **including** work now confined to
calibration, audit and reporting; those are not equivalent timed intervals.
`../codec-trial-runs/zig-audit-v1` contains both full audits and
`../codec-trial-runs/zig-source-v1` the two single-image source reports.

### Transfer to scalar loops (2026-12-25)

`just aot-test` compiles unchanged `bench/loop_nest_seq.lua` through the same
[frontend and counted-loop boundary](../source_eval.zig) as SmallArray. The
[scalar effects](../source_affine.zig) fold nested iteration and immutable
reads, deriving `s → (s + 1506) % 1000003`. Tier 0 agrees at 0, 1, 2, 664,
665 (first wrap), 1024 and 60000 trips (359730). No benchmark names or data
enter the proof. The simpler packed countdown and ascending scalar loop both
assume a supplied numeric first argument, including `arg and arg[1]`.

The proof supports a nonnegative affine function of one reduced carry with a
final positive u32 modulus. Every intermediate, including discarded work,
must stay below 2^53 across the full carry domain. Reject table mutation,
nonlinear products and arithmetic on the outer counter. Composing the map by
squaring needs constant space and at most 32 rounds for a u32 trip count;
it requires neither a prime modulus nor a modular inverse. The tests also
compare a non-unit multiplier against direct iteration. This is an evaluator
transfer test, not a new CLI mode, machine-code backend or price-model result.
## Pi v1 — native transfer (2026-12-25)

[Bound, witness, paired data and replay](../bounds/pi/README.md). The operator
was frozen in `837a1d20`, before the two provider rounds. Synthesis failed
object inspection; no synthesis timing. The subsequent 32-plan search uses
an exact fixed-grid certificate and measured the winner against Antigravity
R2 and Claude R1. These are experiment-only thread CPU measurements, not
isolated calibration, model validation, compiler speedups or JIT policy.
## Grid source transfer (2026-12-25)

[Proof obligations, commands, image identity and compilation budget](../grid.md).
The offline callable reaches the direct-division witness byte for byte. The
50M certificate costs 83.065 ms median from source; do not count this as free
setup or infer a live-JIT win. No new execution-price calibration.

## Cold compiler stages (2026-12-25)

[Gate 6 harness, frozen Leibniz inputs and measurements](../grid.md#gate-6--cold-compilation-profile).
`just aot-profile <fresh-directory> 3 [saved-compiler]` measures fresh processes,
not a warmed sequence. Use the paired mode to evaluate compiler changes; do
not compare these numbers to the earlier in-process series as an A/B.

## Grid certificate trial (2026-12-25)

[Stage-only comparison](../blind/proof/synthesis.md): same answers, different
proof algorithms. See [Filtering exact work](FINDINGS.md#filtering-exact-work)
for the transferable idea and its proof obligations. No execution-price
calibration or compiler timing change.

## Grid compiler transfer (2026-12-25)

[Proof](../grid-proof.md) and [matched Safe compiler comparisons](../grid.md#compiler-transfer).
Raw samples, images and summaries under `.zig-cache/transfer-{exact,filtered,compare}-v3/`;
saved compiler SHA-256 prefix `8a4826d87bf2`, current `a2465c0df1e3`. The earlier
v1/v2 development measurements preceded the final rejection-counter change;
not pooled. No native execution cost-model change.
## Ring native bounds (2026-12-26)

[Trial and operator](../blind/ring/README.md) · [finite search and matched
controls](../bounds/ring/README.md). CPU 3, Ryzen 9900X, Zig 0.17 x86-64-v3.
The independent 10fs witness ties the synthesis on two timed length bands.
Eight matched reduction controls, 128 pairs, separate from cost-model validation.
## Ring source transfer (2026-12-26)

[Proof, exact coefficient comparison and cold baseline](../ring.md). In-process
Zig only. `just aot-ring bench/loop_ring.lua 20000 64 <fresh.bin>` compiles the
whole checksum; `just aot-profile <fresh-dir> 3 '' ring` collects four cases.
The matched caller in `just aot-ring-compare <fresh-file> 3` uses a separate
public input stream and includes length 4096, unlike the blind ranking.
## Ring cold compilation (2026-12-26)

[Matched cold measurements and recovery](../ring.md#final-verification-after-review).
`.zig-cache/ring-profile-v3`, compiler `c9b90d1b5dbc` → `866d459eca6e`;
96 identical images, 13–19% lower paired cold compilation medians. Keep
`.zig-cache/ring-transfer-v3.txt` separate from the blind caller timings.
## Ring full-domain revisions (2026-12-26)

[Protocol and 23 separate scores](../blind/ring-v2/README.md), `563c94ae`.
Same Ryzen, CPU 3 and ISA. Private `~/Projects/ring-v2-trial-runs/` holds
`measure.mah`, `report.mah`, `pair.mah` and raw evidence. The unmodified
operator led the original entries on 22 regions; the old two-score ranking
cannot select a full-domain target. Do not reuse the old 88-row bound as one.

[Revisions](../blind/ring-v2/revisions.md): mixed 8.06 / 7.75 ns for revised Claude R1 / synthesis. Matched ratio 0.962, synthesis ahead in 15/16. No fresh synthesis, no retries.
## Ring full-range native hybrid (2026-12-26)

[Bound, controls, two-seed paired results](../bounds/ring/full.md).
`just trial-ring-full <fresh-directory>`; CPU 3, 16 AB/BA pairs per block.
Private `~/Projects/ring-v2-trial-runs/full-{1,2}`. No provider requests.
## Ring v2 source transfer (2026-12-26)

[All 23 regions, two streams, independent rows and cold baseline](../ring-v2.md).
`just aot-ring-compare <fresh-output> <seed> 3`; the prior v1 recipe signature
and 88-row image are historical. No submitted code enters the compiler.

## Ring v2 cold compilation (2026-12-26)

[Stage medians, all 23 fixtures and JIT notes](../ring-v2.md#gate-6--cold-compilation-to-identical-bytes).
`d0d32a7f` vs batched row preparation, CPU 3, private
`~/Projects/ring-v2-trial-runs/cold-2/`. 552 identical images, 536–679 µs
cold medians after the change. No change to the execution comparison.

## Cyclic late specialization (2026-12-26)

[Controls](../bounds/ring/gap.md) at `d1bb1cb4` and [transfer](../ring-v2.md#late-specialization-supersedes-the-original-image).
CPU 3, `~/Projects/ring-v2-trial-runs/gap-{1,2,3,4,5}` and `shared-{1,2}`.
Rejected gap-4's changed control; gap-5 pins its predecessor. The source
image changed deliberately, the data did not. The new pin follows the
cross-compiler comparison, not the other way around.


[Fixed-image follow-up](../ring-v2.md#gate-6-after-binding): `shared-3`, CPU 3, 522–654 µs after phase hoisting; 552 identical images.
## Packed caller placement

2026-12-26, Zen 5 CPU 3, `33a377b3`, `~/Projects/ring-v2-trial-runs/`.
Freeze with `just aot-baseline .zig-cache/packed-placement`, then compare
`just aot-recheck .zig-cache/packed-placement <fresh> 3`. Baseline `67ad72a6b06c`,
64-byte stack buffers `0834080b0d6f`, both `b6cc63064700`, function alignment
alone `b0d96489a6fe` (compiler SHA-256 prefixes). `objdump -d
--disassemble=aot.compiler.Executable.run` shows entry/loop/call moved from
`104d930/104d9d0/104d9e6` to `104d980/104da20/104da36` for function alone.
Same stack offsets and loop instructions. This moves the caller, not the
304-byte mapped image. It does not isolate a particular front-end mechanism.

Private `check-packed.mah`, `check-short.mah` and `check-count.mah`: 16
alternating pairs per block, exact checksum and image hash checked every time.
Ratios are second/first median [min,max], not pooled across orders.

| packed archive | model, trips | first → second | run ratio |
|---|---|---|---|
| 8 | dependency 10M | base → function | 0.775 [0.231,0.924] |
| 9 | dependency 10M | base → both | 0.766 [0.697,1.016] |
| 10 | dependency 10M | function → both | 0.988 [0.217,1.133] |
| 11 | dependency 10M | both → base | 1.289 [0.196,1.367] |
| 12 | dependency 10M | function → base | 1.299 [0.935,2.440] |
| 13 | dependency 1M | base → function | 0.746 [0.345,1.066] |
| 14 | dependency 1M | base → both | 0.971 [0.285,1.647] |
| 15 | dependency 1M | function → base | 1.285 [0.701,1.872] |
| 16 | dependency 1M | both → base | 1.235 [0.471,2.083] |
| 17 | count 10M | base → function | 1.001 [0.922,1.053] |
| 18 | count 10M | function → base | 1.003 [0.949,1.060] |

Buffers alone (exploratory median 0.994) did not explain the effect.
`shared-4` with both reversed direction on dependency (1.045; sibling busy
53/55 ticks). `shared-5` with function only: dependency 0.772 [0.205,0.989]
(4/39 ticks), count 0.999, width medians 0.970–1.010, Pi 1.000–1.004,
ring batches 0.985–1.005. No changed alternatives, images or work. Width 16
cold 1.097 [0.732,1.909] is inconclusive; alignment changes no compile work.
Keep only the common caller alignment to stabilize its offset across relinks.
No kernel speedup, claim about all placements, or new scorer coefficient.
