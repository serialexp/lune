---
name: aot-native-trial
description: Run or resume Mahina's native-first AOT experiments. Use before choosing a workload, contacting providers, writing a judge, comparing native code, bounding optimality, deriving compiler changes from a benchmark, or optimizing AOT compilation time. Also use after handoff or compaction on experiment/aot.
---

# Work backwards from measured native code

The question is **what code should run, and what must Mahina prove to emit it?**
Not “what can today's evaluator handle?” A correct formula, fast prototype or
passing parity test is not a native reference. A compiler feature is not the
first deliverable. Do not let an existing IR, benchmark name or current proof
vocabulary decide which implementations compete.

**A trial ends with a general rule that speeds up unrelated programs, not with
reproducing that one program's machine code** (`CLAUDE.md`, Rule Z-6). The
native reference shows what is possible and why. The compiler change is the
general rule learned from it. If no general rule comes out, record what was
learned and leave the compiler unchanged.

## Recover the experiment before acting

1. Read Bart's latest instructions, `CLAUDE.md`, `aot/README.md` (especially
   Outstanding and Decisions), the top of `CURRENT_TASK.md`, `git status -sb`
   and the relevant history. After compaction, check the original decision or
   measurement, not just the last “next” sentence. A handoff is not permission
   to skip a phase. Respect pauses; check queued jobs before saying work stopped.
2. Run `just --list` and read the relevant recipe bodies **before writing a
   command, harness or delegation prompt**. Read `aot/blind/README.md`, the
   packet, `round-1.md`, `round-2.md`, `synthesis.md` in that directory, and
   `aot/bounds/README.md`. For CPU work read `aot/cost/FINDINGS.md` first,
   then `aot/cost/README.md` and `docs/design/90-native-cost-graph.md`.
3. State the current phase, evidence already admissible, missing evidence and
   next action. Check `aot/blind/workloads.mah` for **this cohort**. `codec-v1`
   pins historical SmallArray feedback; `pi-v1` has its own archive and pins.
   `just trial-bounds` still searches only the SmallArray grammar. Never treat
   that as a bound for another workload.
4. If the workload is new, extend the existing workflow with a versioned packet,
   contract-specific oracle and bounds, preserving old cohorts and their replay.
   Reuse invitation, isolation, records, pairing and feedback mechanisms. No
   parallel ad hoc judge. Zig for performance-sensitive work including search;
   Mahina for orchestration, independent checks and reports. No new Python;
   migrate touched legacy scripts. Test locally with mocked providers first.

## Standard shared-compiler regression check

Before editing shared AOT compiler machinery, run `just aot-baseline <fresh-base>`.
After the change run `just aot-recheck <base> <fresh-report> 3` on the same
host, alongside the correctness gates. See `aot/README.md` → Shared compiler
recheck. Review each changed image, selection, proof/work count and material
stage or execution regression separately; report failures and inconclusive
rows. Never silently refresh a pin, compare an edited tree with itself as
before/after evidence, or turn timing into a unit-test threshold. Register
new transferred workloads in the matrix as they land. These public regression
fixtures do not replace private matched trials or authorize provider calls.

## Gates, in order

### 1. Freeze the question and establish our own native reference

Choose an unrelated unchanged program for the behavior it exercises. Read it;
check representative and boundary answers against tier 0. Specify what is
observable, what varies at runtime, valid inputs, failure behavior, ABI, ISA,
allowed transformations and memory, caller, units and input distribution.
Distinguish whole-program, per-call and per-iteration contracts. A candidate cannot narrow the domain. Only Bart may change it.
Score both endpoints and systematic interiors (~10 anchors per independent
axis, all values for smaller ranges), cross axes, and time private mixed
holdouts and recovery regimes. Correctness-only coverage is not enough.
Freeze the sampling rule before invitations. Report every region separately,
including failures, through bounds, source transfer and compilation work.
Never promote a subset win to a domain win. A fixed answer for the board argument proves nothing. Do not forbid
a legal faster algorithm merely because the current compiler cannot express it.

Write and measure our best native code **before seeing other submissions**.
Our reference is x86-64 assembly; entries are C or assembly (`entry.c` or
`entry.S`), never Zig. A Zig build shows what LLVM makes of the program: keep
it as a labelled comparison only. Older sealed cohorts that took `entry.zig`
stay as they are and are no precedent for a new packet.
Keep it out of the blind cohort. Only compare identical contracts. Freeze the
public packet, private oracle, resource limits, scoring protocol and revision
budget before invitations. Write-protect every newly pinned Gate 1 VM binary
(`gate1-vm/mahina` with `chmod 0555`, `SHA256SUMS` with `chmod 0444`) — never
leave pinned binaries writable (`0755`/`0644`). Exercise the judge on a correct control, deliberately
wrong answers, boundary cases, ABI violations and isolation failures. Use
`just trial-test` and the relevant native tests; check what they actually cover.
No provider calls from tests. Fail closed if the judge or isolation is missing.

### 2. Independent first round

Use the authorized providers through the checked `just trial-claude ID`,
`just trial-agy ID`, `just trial-grok ID`, `just trial-codex ID` routes for this packet.
Each is **one manual paid request**, not a retry loop. Do not substitute local
workers, several instances of one model, a reviewer or a resumed chat. Respect
an explicitly named subset. If a route is unavailable, record the gap.

Send only the identical exported task and ABI to fresh, restricted sessions.
No checkout, forum, tools, prior discussion, guesses, source hints, controls,
judge, seed, other answers or scores. Record exact request, profile, versions,
packet hashes, response and provenance privately in fresh per-run directories.
Do not claim isolation you cannot verify. Keep contaminated runs separate.
Seal the independent submissions before sharing any solution information.

Review source manually before scoring. Never execute submitted commands, fix
an entrant's code, or link it directly into a host benchmark. Use the existing
isolated compile, inspect, link and run stages with no host fallback. Audit
actual emitted code, ABI, effects, ranges and undefined behavior. Preserve
failures as failures. Store source hashes, disassembly and raw samples privately.

### 3. Measure, then give exactly one private revision opportunity

Same host/core, seed, flags, judge, caller and inputs. Warm up, rotate order,
record repeated process medians and spread. For close comparisons compile once,
pair back-to-back AB/BA, reverse order across blocks and record SMT activity.
The v1 precedent was five first-round runs, then 16 alternating pairs per block.
Do not select the best run, pool unlike blocks or call a reversal a win.
Affinity is not isolation. Never reserve cores or change host policy without
specific approval. Keep private seeds and holdouts sealed.

Use `just trial-score` and `just trial-pair` as documented in
`aot/blind/README.md`. For new cohorts, after manual review use `just trial-pin`
to bind the accepted entry. `just trial-revise ID PROVIDER` must select that pin, not the
latest directory. Fresh request: original packet plus **only their own** source,
disassembly and timing summary, or a sanitized failure category. No rankings,
raw diagnostics, suggestions or other entries. One revision per provider; a
timeout consumes the attempt. No repair or third round within a cohort. If the scoring question changes,
version the packet and judge, rescore unchanged sources and reference, and
obtain explicit authorization for any new requests. Keep one fresh private
lane per authorized version, including synthesis separately, with only its
own new scores and evidence or a sanitized failure. Never reset old attempts. Rejudge unchanged;
compare each revision to its own baseline and retain the last valid entry.

### 4. Synthesize separately, then try to beat it

Only after sealing both rounds, provide a separate fresh synthesis session with
numbered accepted sources from both rounds, disassemblies, timing summaries and
original contract. No identities, rankings, seed or judge. The v1 precedent was
one Claude synthesis, not another blind entry. Rejudge and pair against each
provider's latest valid entry. Keep distinct objectives separate. Use controlled
swaps to explain differences; do not infer causes from a leaderboard.

Attempt a lower bound **before compiler work**. Derive unavoidable effects and
dependencies, state ISA and caller assumptions, then define a finite search
space and objective. Check completeness within it, enumerate, materialize and
verify shortest witnesses, and time them against the best measured code. Report
separately: general lower bound, exact minimum within the grammar, resource
model floor, best measured implementation and remaining gap. Say what is still
unknown. SmallArray's ten 26-instruction witnesses all lost to a 34-instruction
body. Neither shortest nor fastest observed means globally optimal.

### 5. Only now work back to unchanged source

For each important instruction or eliminated operation list the required fact,
its proof or guard, a counterexample and recovery obligation. Observations can
price a choice, never legalize it. State the general rule behind each gain and
the kinds of unrelated program it should help before writing it. Derive its
facts from unchanged source; check observable behavior and rejection cases
independently. Do not aim to reproduce the witness image: a proved match on one
program's shape, a prefilled answer or a closed form for one kind of sum is
still a benchmark recognizer. Measure the rule with it switched on and off, for
compile time and run time, on real scripts and other programs its author did
not write or see. Remove it if it helps only one program or its variations.
Keep legal generation, dependency graphs, replaceable scoring and selection
separate. Extract reusable boundaries as evidence identifies them; no benchmark
recognizers. Leave the live JIT alone unless explicitly asked.

Freeze predictions before collecting validation timings. Preserve misses, ties
and abstentions. Measure compilation separately from execution, compare matched
callers and account for work moved between compilation and execution.
Do not chase a residual that cannot change the decision. Run applicable `just`
gates (`aot-test`, `aot-source-test`, `cost-test`, `test`); never use wall-clock
assertions as correctness tests.

### 5B. Mandatory pre-freeze, private-scoring & canonical pre-seal gates (STRICT ORDER, BLOCKING)

Every Gate 5A candidate MUST progress through these four strictly ordered,
non-circular stages (no exceptions, no prose-only waivers). Keep **Gate 5
Safe/Fast parity & leak checks** strictly distinct from **genuine Gate 6**
(below: cold compile-time profiling, same-output optimization, and documented
JIT transfer candidates):

1. **Pre-Freeze Gate (MUST pass BEFORE freezing `gate5-candidate/`):**
   - **External AST & unit gates:** `aot/check/arch_gate.zig` (outside
     `aot/whole/`, verifying single-pipeline `compile.zig`, strict multi-stratum
     acyclic stage-import DAG with `u_cache` strictly earlier than `u_avx2`,
     true `opaque {}` `CheckedAsm` isolation from raw `x64`/`rt.raw`/`elf.alignLeaf`
     outside `u_cache.zig` + allowlisted Phase 1 leaves + test-only allowlist,
     zero `[256]` reg arrays / `u256` reg bitsets / `u8` offset muls /
     unguarded reachable `unreachable`, with BOTH positive DAG-mirroring and
     negative rejection fixtures) and `just aot-test` (including audited
     repros, fixed-seed fuzzer, and edge-case matrix) MUST pass.
   - **Gate 5 determinism & leak checks:** ReleaseSafe and ReleaseFast
     candidate binaries emit bit-identical ELFs across fixtures with `0` leaks.
   - **Differential Fuzzer Gate (`>= 10,000` distinct admitted & executed seeds):**
     Run the shared Mahina/Zig fuzzer in `--aot <aot-compile>` mode (using
     AOT-compatible profile flags that omit untrialed `pcall`/metamethods/
     coroutines) comparing `tier-0 VM == AOT(--no-opt) == AOT(full-opt)` on
     stdout, stderr/traceback, and exit code. Require `>= 10,000` **distinct**
     admitted & executed programs with fixed per-family minimums and
     reachability witnesses (track independently-expected untrialed refusals
     separately; any compiler panic, binary crash/signal, timeout, truncation,
     or unexpected refusal is a hard failure) and bind the report to the
     candidate binary SHA-256.
   - **Genuine Gate 6 (Section 6 below):** cold compile-time profiling,
     same-output compile-speed optimization, and documented determinism/
     replay-safe JIT transfer candidates recorded in `rule.md`.
   - **Independent LLM "WTF?!" Architectural & Process Sanity Audit (BLOCKING):**
     An independent LLM (different provider/model family from the implementer,
     fresh context) conducts a hostile **"WTF?!" audit** of the full diff, file
     layout, compiler structure, AST gates, and trial process. Any Critical or
     High boneheaded architectural, structural, or process shortcut
     (duplication, multi-arm dispatch, hacks, skipped gates, benchmark
     overfitting, unsound assumptions) **BLOCKS freeze**; resolve findings
     under **Rule Z-9** bounded rounds (max 3 rounds, settled by concrete
     evidence — no unlimited veto loops).
2. **Immutable Freeze (`gate5-candidate/`):**
   - Build and freeze ReleaseSafe `aot-compile`, ReleaseFast `aot-compile-peer`,
     `candidate.tsv`, and `SHA256SUMS` with zero subsequent compiler edits.
   - Immediately write-protect the frozen bundle: `chmod 0555` on
     `gate5-candidate/{aot-compile,aot-compile-peer}` and `chmod 0444` on
     `gate5-candidate/{candidate.tsv,SHA256SUMS}` (never writable `0755`/`0644`;
     keep `.zig-cache/aot-compile` writable `0755` for Zig builds), and verify
     with `sha256sum -c SHA256SUMS` and `aot/check/preseal.mah --freeze-dir`.
3. **Independent Unseen Private Scoring (`@stormy-wolf`):**
   - **New unseen cohort holdout:** score the new cohort's unseen private
     holdout preset (`0` failures, `0` `JIT PROCESS FAILURE`s, `0` `tier0`/`jit`
     regressions).
   - **O(1) 3-cohort previously sealed regression checks** (explicitly labeled
     **regression checks**, not fresh unseen holdouts — an explicit O(1) sample
     bound rather than exhaustive O(N) re-timing): run 3 previously sealed
     presets spaced equally across **chronological first-seal commit order**
     (tie-breaking same-commit cohorts alphabetically): `i_k = floor(k * N / 3)`
     for `k = 1, 2, 3` when `N > 3` (or all `N` when `N <= 3`) — at `N = 10`:
     `#3 cli-number-v1`, `#6 dense-loop-v1`, and `#10 cross-call-loop-v1`.
     Record **BOTH** `vs --jit-native` (`0` correctness/refusal failures and
     `0` `JIT PROCESS FAILURE`s, where `JIT PROCESS FAILURE` = `warm_ns` or
     `cold_ns` strictly slower than `--jit-native` per
     `aot/trials/score.mah:83–95`) **AND** `vs previous sealed binary` per
     metric (`warm_ns`, `cold_ns`, `peak_bytes`, `image_bytes`, `syscall_count`,
     `compile_ns`). Earlier cohorts' correctness checks remain covered locally
     in `just aot-test`.
4. **Canonical Fail-Closed Pre-Seal Gate (`just aot-preseal-check <cohort>`):**
   - Wired directly into the canonical `justfile` release/trial validation
     path (NOT an optional manual wrapper!), alongside frozen
     `aot/trials/record.mah`. Fails closed before committing `seal.tsv` and
     `aot/trials/ledger.tsv` unless ALL Stage 1–3 artifacts (AST gate, Gate 5
     Safe/Fast parity & leak checks, `>= 10,000` distinct admitted/executed
     fuzz report, genuine Gate 6 compile-time profile & JIT transfer notes,
     resolved "WTF?!" audit record, attested `private.tsv` / `private.sha256`,
     and 3-cohort `vs-jit` + `vs-previous` regression receipts) exist, report
     **zero failed checks and zero `JIT PROCESS FAILURE`s** (failing closed
     whenever any receipt reports a failure), and match the exact frozen
     `candidate.tsv` and live ReleaseSafe binary SHA-256.

### 6. Compile faster with the same output and record potential JIT uses

Every workload round includes this gate after the general rule lands. Freeze
the compiler's own output for the measured programs, unchanged sources,
accepted domain, proof obligations, guards, recovery and caller. The first
compilation timing is the baseline.

1. Profile cold AOT compilation from source to callable code. Optimize the
   dominant work and verify the same image modulo relocation. Follow
   `aot/README.md` → “Time to the same code” for measurements and stop criteria.
   For grid folds see `aot/grid.md` → “Gate 6”: run `just aot-profile` with a
   fresh directory and save the instrumented compiler before editing. Use the
   saved binary as the baseline for alternating pairs. Extend the Mahina runner
   with frozen fixtures and stage adapters for other transformations.
2. Identify which steps still fit tighter budgets using measured AOT costs
   and work bounds. Separate required proofs from optional search. A different
   kernel, narrower contract or deferred work is not a compile-speed win.
3. Record potential JIT applications in the workload report: reusable facts
   and transformations, required guards and recovery, costs that may block
   transfer and open questions. State why if no application is apparent.
   These are hypotheses for later, not JIT measurements. Do not implement or
   simulate a JIT pass as part of the AOT round.

## Leave a reproducible trail

At each gate record the contract/version, commands, revisions, accepted and
rejected evidence, private archive locations (not secrets), uncertainties and
next decision. Keep trial reports with the cohort; update the cost log and
findings by phenomenon when conclusions change. At a stop, put the **first
unmet gate** in `CURRENT_TASK.md`. Do not resume at a later phase merely because
prototype files exist. Continue authorized work without asking for a vote at
every step; stop for a real decision, missing authorization or an explicit pause.
