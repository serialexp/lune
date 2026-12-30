# 94 — Unified AOT Compiler Pipeline (Rule Z-7 Consolidation)

Status: draft, not yet implemented
Owner: Bart + AOT team
Last updated: 2026-12-30

## Implementation status

Tracking the consolidation from the current 10-arm multi-compiler dispatch in
`aot/whole/compile.zig` (~63.1k LOC across `aot/whole/*.zig`, 49.5k LOC across
five overlapping whole-program compilers + 9.5k LOC of untrialed legacy
compiler files) to **ONE** unified whole-program AOT pipeline with **ZERO**
fallback arms and **0 untrialed language-lowering / IR operations**, sealed via
a fresh `unified-pipeline-v1` trial (Rule Z-0).

### Done

_(nothing yet)_

### Outstanding

- [x] **Review — Steering + independent hostile "WTF?!" architecture review of doc 94 (3/3 rounds completed under Rule Z-9).** Resolved all 10 findings plus Round 3 residuals (`C3` complete outgoing physical state on `jcc`, `H8` sparse border query, `../machine_x64.zig` ban, orchestrator label passing, `Aliases:1428–1429` citation, and fail-closed receipt check).
- [ ] **Slice 0 — `unified-pipeline-v1` Gate 1–4 trial.** Author pure-behavioral, compact freestanding C17 / GNU x86-64-v3 blind contract (`aot/blind/unified-pipeline-v1/`, `<= 16 KiB` `.text` budget, registered in `build.zig:339`, `aot/blind/workloads.mah:765–790`, `aot/blind/sandbox.mah:403–421, 434–471`), handwritten x86-64-v3 reference, isolated judge, CPU-3 timing, freeze, R1/R2 across `claude`/`codex`/`agy`, separate Claude synthesis, controlled swaps, and finite Zig bounds search.
- [ ] **Slice 1 — Unified CFG & pre-SSA upvalue promotion (`u_cfg.zig`).** Dynamic register tables (zero `[256]` caps), per-activation/re-entry & close-edge upvalue cell promotion before dataflow, loop tree, open-span (`all_results`) descriptors, and exact source-span / call-arity metadata.
- [ ] **Slice 2 — Unified proof, effect, escape, alias & static-lifetime engine (`u_proof.zig`).** Single monotone lattice with explicit unknown-call & resource budgets (doc 93:109–146), uniform store propagation across all mutating ops, sound interprocedural init-before-read, overflow-aware intervals, compiler-hoisted base invalidation across inline stores/rehash/grow and may-grow calls, and 100% static lifetime classes (accepting bounded enclosing-scope region cycles; refusing unbounded dynamic-churn cycles with `UnprovedTableLifetime`; zero tracing GC).
- [ ] **Slice 3 — Unified storage, layout & verified lowering planner (`u_layout.zig`, `u_plan.zig`).** One typed, mechanically verified lowering plan unifying scalar/register, stack, loop-reset scratch, dense 1B/8B arrays, closed-shape AoS & hot/cold records, boxed9/SwissTable dynamic tables, guarded <=8-target dispatch, hot-loop inlining, preheader loop versioning, and RAW/WAR/WAW-safe 4-wide AVX2 planning (`u_vec` consumes `u_plan` without re-checking eligibility).
- [ ] **Slice 4 — True `opaque {}` `CheckedAsm` encapsulation, modular data-owned emitters, shared runtime & faults (`u_cache.zig`, `u_avx2.zig`, `u_ops.zig`, `u_table_emit.zig`, `u_call_emit.zig`, `u_ctrl_emit.zig`, `u_vec.zig`, `u_rt.zig`, `u_fault.zig`, `u_emit.zig`, `u_compile.zig`).** `CheckedAsm` is a genuine Zig `opaque {}` type (internal state cast ONLY inside `u_cache.zig`), explicit closed leaf adapters flushing dirty regs before leaf calls, explicit `EFLAGS` + `jcc` taken/fallthrough edge reconciliation + `syscall` clobber mask; identical IR lowering in `--no-opt` and full-opt; exact VM semantics; dead-runtime elimination preserving Phase 1A–1E ELF sizes.
- [ ] **Slice 5 — External AST architecture gate (`aot/check/arch_gate.zig`, wired into `just aot-test` & `just test`).** Lives outside `aot/whole/` (not inventoried by `inventory.zig`), verifies the strict multi-stratum acyclic stage-import DAG (`u_cache` strictly earlier than `u_avx2`), complete `compile.zig` frontend allowlist, `elf.zig:9` & test-only `*_test.zig` separation, raw `x64`/`rt.raw` isolation, and `[256]`/`u256`/`u8`/reachable-`unreachable` bans, backed by BOTH positive DAG-mirroring fixtures and negative rejection fixtures.
- [ ] **Slice 6 — Staged shared differential fuzzer (`tools/fuzz_jit.py` -> Mahina/Zig, Rule #1).** Stage 1 (pre-Gate 5A): build shared Mahina/Zig runner + oracle + `--no-opt` CLI flag (`aot_whole.zig:11–49` covered in `covers`), add AOT-compatible profile flags (omitting untrialed `pcall`/metamethods/coroutines on shared shapes from `tools/fuzz_jit.py:3725–3742` so seeds compile and execute natively in AOT), add 3 AOT bug-family shapes (`F1`–`F9`), wire fast fixed-seed suite into `just aot-test`, and enforce `>= 10,000` distinct admitted & executed seeds with per-family minimums and reachability witnesses bound to candidate SHA-256. Stage 2 (follow-up): migrate remaining JIT-only shapes + `--variants`/keyframes/seed-replay parity and retire `tools/fuzz_jit.py`.
- [ ] **Slice 7 — Cutover, consumer migration & retirement of 116 superseded/legacy files (~60.6k LOC).** Wire `compile.zig` to `u_compile.compile` ONLY; migrate all 6 consumers (`aot.zig:7–21`, `aot/blind/test_text.mah:70–103`, `globals.zig:3–19`, `cli_startup.zig:292,316–325,380–381`, `aot/cost/test_source.mah:173–177`, `aot/whole/test.mah`); keep inert `fn addTextLeaves(...) void {}` stub in `build.zig` (covering `build.standalone` and `fn.build.addTextLeaves` in `covers`) and all 6 fixed `inventory.zig:184` paths intact; delete 116 superseded/legacy files leaving **0 untrialed language-lowering / IR operations** in `aot/trials/ledger.tsv`.
- [ ] **Slice 8 — 4-stage Pre-Freeze / Freeze / Private-Scoring / Canonical `just aot-preseal-check` workflow, genuine Gate 6 & atomic seal.** Pass Pre-Freeze Gate (AST gate, `just aot-test` incl. 75 audited repros & 9 examples, `>= 10,000` distinct admitted/executed fuzz seeds, Rule Z-9 bounded hostile LLM "WTF?!" audit, Gate 5 Safe/Fast parity & leak checks, AND genuine Gate 6 cold compile-time profiling + same-output optimization + JIT transfer candidates), freeze `gate5-candidate/`, score unseen `unified-pipeline-v1` + 3 evenly-spaced prior regression presets (`#3 cli-number-v1`, `#6 dense-loop-v1`, `#10 cross-call-loop-v1`, reporting BOTH `vs --jit-native` and `vs previous sealed binary`), run canonical `just aot-preseal-check unified-pipeline-v1`, and atomically seal.
- [ ] **Question only building can answer — Unified compile-time budget vs prior phases.** Confirm single-pass unified `compile_ns` matches or beats Phase 3 (`cross-call-loop-v1`) on small CLI scripts and medium multi-helper scripts once dead-pass overhead from 10 sequential rejection attempts is removed.
- [ ] **Question only building can answer — Exact open-example ELF size & speed under unified dead-runtime elimination.** Verify all 9 open examples (`dirty`, `frames`, `interest`, `inventory`, `oscillator`, `random`, `seating`, `sensors`, `survey`) beat `--jit-native` cleanly and drop the 6 previously-legacy examples from ~145 KiB to ~4–12 KiB.
- [ ] **Defer — Stage 2 JIT-only fuzzer shape migration, `--variants`/keyframes parity & retirement of `tools/fuzz_jit.py`.** Complete immediately after `unified-pipeline-v1` seals so remaining JIT-only shapes move to the shared Mahina/Zig fuzzer without blocking consolidation.
- [ ] **Defer — Untrialed language features (`io.write`, `string.format`, `pairs`/`ipairs`/`next`, varargs `...`, `<close>`/`__close`).** Cleanly refuse with `op + line` in `unified-pipeline-v1`; admit each later in-place into the unified modules via its own dedicated trial cohort.

---

## Why this exists

A strictly read-only line-by-line audit of all 10 sealed cohorts at HEAD
`795b5d18` (`/home/bart/Projects/aot-sealed-audit/REPORT.md`) uncovered **78
findings** (**75 live verified `.mah` repros**, **1 shadowed bug**, **2 latent
bugs**) — including 33 Critical bugs (SIGSEGV, UAF, stack smash into stdout,
compiler panics, severe silent data corruption), 35 High bugs, 5 Medium bugs,
and 2 Low bugs.

The root cause is structural, not incidental. Over Phases 1–3, each cohort
landed as a self-contained mini-compiler chained into `aot/whole/compile.zig`:

```text
compile.zig (current — 10 competing top-level arms + 2 fallback hooks):
  1. cli_startup.compile()           (Phase 1A,   386 LOC)
  2. cli_print.compile()             (Phase 1B,  1006 LOC)
  3. cli_number.compile()            (Phase 1C,  1114 LOC)
  4. cli_arith.compile()             (Phase 1D,  1000 LOC)
  5. cross_call_loop.compile()       (Phase 3,  17968 LOC)
  6. record_shape.compilePureRecords (Phase 2A,  5594 LOC)
  7. dense_loop.compile()            (Phase 1F,  4319 LOC)
  8. record_shape.compile()          (Phase 2A,  shared)
  9. call_closure.compile()          (Phase 2B, 11901 LOC)
 10. table_fallback.compile()        (Phase 2C,  9746 LOC)
 11. lower.zig -> lift/extent/emit   (Legacy,    9485 LOC, untrialed)
     └─ + 2× cross_call_loop.compileFallback() catch arms
```

Five separate whole-program compilers (`dense_loop*`, `record_shape*`,
`call_closure*`, `table_fallback*`, `cross_call_loop*`) total **49,528 LOC**
across **56 files**, plus 10 top-level `cli_*` mini-compiler files (1,566 LOC)
and 50 untrialed legacy compiler/leaf files (9,485 LOC) = **60,579 LOC** of
duplicated or untrialed frontends, CFGs, proofs, register caches, arithmetic
emitters, fault stubs, and ELF builders. Every single bug family in the audit
was invented, half-fixed in one copy, and re-broken or shadowed in the other
four. Six of the nine open examples in `aot/whole/examples/` (`dirty`,
`frames`, `seating`, `interest`, `oscillator`, `random`) still fell through all
10 arms into the 145 KiB untrialed legacy `emit.zig` pipeline.

Per **Rule Z-7** ("if the foundation is wrong, fix the foundation now") and
**Rule Z-0** ("no trial, no landing"), patching 75 bugs across five redundant
compilers would be polishing sand. We replace the multi-arm `if`-chain and the
untrialed legacy tail with **ONE** unified whole-program compiler pipeline,
enforce its invariants mechanically via an external AST gate and true `opaque {}`
`CheckedAsm` encapsulation, preserve every proven performance win from Phases
1–3, eliminate all 9 bug families structurally, and seal the consolidation
through a fresh `unified-pipeline-v1` trial.

---

## Goals

1. **Literally ONE compiler pipeline in `aot/whole/compile.zig`:**
   `parse -> bytecode -> u_cfg -> u_proof -> u_layout -> u_plan -> u_emit -> elf`.
   Zero competing `if (try phaseX.compile(...))` fallbacks, zero legacy
   untrialed fallback, and **0 untrialed language-lowering / IR operations**
   (`ledger.mah:84–109` summary = `0/0`).
2. **Mechanical enforcement — zero prose-only architectural rules:**
   External Zig AST gate (`aot/check/arch_gate.zig`, outside `aot/whole/`),
   genuine Zig `opaque {}` `CheckedAsm` encapsulation with flushing closed leaf
   adapters, `EFLAGS`/edge reconciliation, `>= 10,000` distinct admitted &
   executed differential fuzz seeds, a blocking independent LLM "WTF?!" audit
   before freeze (Rule Z-9 bounded), and a canonical fail-closed
   `just aot-preseal-check <cohort>` release gate before seal.
3. **Eliminate all 78 audit findings by construction:** every bug family
   (`TODO:5335..5337`, `C1–C33`, `H1–H35`, `M1–M5`, `L1–L2`) is prevented by a
   single structural invariant matching tier-0 VM source files bit-for-bit.
4. **100% static lifetime memory — zero tracing GC:** strictly preserve Bart's
   2026-12-29 memory & explicitness policy (`docs/design/93-whole-program-inference.md`
   §Memory model): accept bounded enclosing-scope/per-program region cycles
   freed together at region exit, refuse unbounded dynamic-churn cycles cleanly
   with `UnprovedTableLifetime`.
5. **Preserve measured performance wins from Phases 1–3 (preservation goal
   verified via the O(1) 3-cohort sample):** target zero regressions and enforce
   zero failures / zero `JIT PROCESS FAILURE`s on the new `unified-pipeline-v1`
   unseen holdout plus the **O(1) 3-cohort chronological regression sample**
   (`#3 cli-number-v1`, `#6 dense-loop-v1`, `#10 cross-call-loop-v1`, reporting
   both `vs --jit-native` and `vs previous sealed binary` — an explicit O(1)
   sample check, not an exhaustive proof over untested historical holdouts);
   keep tiny CLI ELFs (~830 B – 2 KiB) via dead-runtime elimination.
6. **~4× net LOC reduction & clean ledger retirement:** delete 116 superseded
   and legacy files (~60.6k LOC) from `aot/whole/` and migrate all 6 repo
   consumers cleanly in one atomic `unified-pipeline-v1` seal.
7. **Strict frozen `inventory.zig` compatibility:** obey every constraint of
   frozen `aot/trials/inventory.zig` (`H.guard(pin)`): flat `aot/whole/*.zig`
   layout, all 6 hard-opened fixed paths (`inventory.zig:184`) intact, inert
   `fn addTextLeaves` stub in `build.zig` (`inventory.zig:116–142`), and
   untouched `aot/trials/images.tsv` / `aot/trials/*.mah`.

## Non-goals (v1)

- **No tracing GC or reference-counting runtime.** Unbounded dynamic cyclic
  churn refuses cleanly with `UnprovedTableLifetime`.
- **No new untrialed language features inside `unified-pipeline-v1`.** The 5
  untrialed features previously handled only by legacy (`io.write`,
  `string.format`, `pairs`/`ipairs`/`next`, varargs `...`, `<close>`/`__close`)
  refuse cleanly at source location until admitted in-place by dedicated
  follow-up trials.
- **No changes to the frozen trial checker (`aot/trials/*.mah`,
  `aot/trials/inventory.zig`, `aot/trials/images.tsv`) or live JIT.**
- **No language syntax additions in this pass.**

---

## Hard Architectural Invariant: Zero Top-Level Compiler `if`-Chain

### Exact `aot/whole/compile.zig` Entry Flow (Sole ELF Publisher)

`aot/whole/compile.zig` remains the **sole ELF publisher** (`elf.publish`) and
has **literally ONE** compilation path from parsed bytecode to machine code —
zero fallback arms, zero legacy tail, zero hidden inner mini-compilers:

```text
source
  └─ parser.parse -> compiler.compileWithOptions -> chunk.proto
       └─ (if options.census) census.run -> return
       └─ u_compile.compile(gpa, chunk.proto, path, options, failure)
            1. u_cfg.build       — single semantic CFG, loop tree, pre-SSA cells
            2. u_proof.analyze   — single monotone lattice, effects, escape, lifetimes
            3. u_layout.select   — storage classes & layouts from frozen proof facts
            4. u_plan.plan       — single mechanically verified typed lowering plan
            5. u_emit.emit       — ONE exhaustive IR emitter (CheckedAsm + dead-rt elim)
       └─ elf.publish            — sole ELF image publisher in compile.zig
```

**No hidden inner dispatch:**

- `u_cfg` + `u_proof` produce **ONE** semantic CFG/effect IR with explicit
  unknown-call summaries and fixed-point / per-site resource budgets matching
  `docs/design/93-whole-program-inference.md:109–146` (max 4 tracked sites/targets
  before widening to `top_sites`, 2-step interval widening, bounded SCC
  iteration, single conservative unknown-call summary).
- `u_plan` produces **ONE** typed lowering plan and runs a mechanical
  post-rewrite verifier (`u_plan.verify`) checking every proof invariant
  (dominance, alias/effect exclusions, presence masks, bounds, reduction types)
  before emission starts.
- `u_vec` consumes `u_plan`'s verified `VecLoopPlan` directly without
  re-running legality/proof checks.
- `u_emit` (split cleanly by data ownership across `u_ops`, `u_table_emit`,
  `u_call_emit`, `u_ctrl_emit`, `u_vec`) lowers **ONE** exhaustive IR
  identically in both `--no-opt` (optimizations disabled in `u_plan` — no
  inlining, no loop versioning, no hoisting, no AVX2 — still emitting the same
  unified IR!) and full-opt modes. There is no "fast-path mini-compiler" inside
  `u_emit`.
- Future cohorts **never** add a second compiler arm to `compile.zig` or a
  parallel `phaseN_*.zig` copy: they edit the unified `u_*.zig` modules in
  place (old sealed revisions live in git history).

### How Phases 1A–1E Become Shared On-Demand Leaf Libraries

The audit confirmed all five Phase 1A–1E subsystems (`cli_startup`,
`cli_print*`, `cli_number*`, `cli_arith*`, `dense_alloc`) have **0 bugs**.
Their wins live in their machine-code leaves, not in separate top-level
`compile()` drivers:

1. **9 audited Phase 1 leaf runtime files stay untouched in `aot/whole/`**
   (keeping their existing seals valid verbatim in `aot/trials/ledger.tsv`,
   ~1,690 LOC, allowlisted in `aot/check/arch_gate.zig`):
   - `cli_print_rt.zig` (261 LOC) — 4 KiB buffered stdout, integer formatting
   - `cli_print_float.zig` (246 LOC) — exact shortest IEEE-754 float formatting
   - `cli_print_powers.zig` (91 LOC) — split decimal powers table
   - `cli_number_parse.zig` (309 LOC) — exact decimal/hex `tonumber` parser
   - `cli_number_exact.zig` (251 LOC) — exact fallback decimal parser
   - `cli_number_powers.zig` (105 LOC) — decimal power tables
   - `cli_arith_mod.zig` (177 LOC) — exact IEEE-754 float modulo / floor-mod kernel
   - `cli_arith_gap.zig` (114 LOC) — float-mod gap correction helper
   - `dense_alloc.zig` (135 LOC) — unboxed 8B dense-array `mmap`/`mremap`/`madvise`(THP+populate)/`munmap` runtime (called **only** on descriptor-indirected scalar arrays whose base pointer is invalidated across inline stores/rehash/grow and may-grow calls and whose element addresses never escape)
2. **`cli_startup.zig` drops its 18-line `pub fn compile(...)` wrapper** (and
   updates its internal tests at `cli_startup.zig:292,316–325,380–381` to test
   `emitArgvUtf8Prelude` / `u_compile.compile`), becoming a pure prelude leaf
   re-sealed in `unified-pipeline-v1`.
3. **All 4 separate top-level `cli_*` mini-compilers are deleted**
   (`cli_print.zig`, `cli_number.zig`, `cli_number_emit.zig`, `cli_arith.zig`,
   `cli_arith_emit.zig`, `cli_arith_fault.zig`, `cli_arith_ops.zig`, plus their
   3 `compile()`-driver `*_test.zig` files whose leaf unit tests migrate into
   `u_test.zig`).
4. **Dead-Runtime Elimination (`u_emit.RuntimeUsage`):** `u_emit` tracks an
   exact bitmask of referenced runtime stubs and emits **only** what the
   program uses — keeping empty scripts at ~830 B (`cli_startup` prelude +
   `exit(0)`), constant `print` scripts at ~1–2 KiB with deduplicated constant
   spans (`cli-print-v2`), and straight-line `tonumber`/int-arith CLI scripts
   at `cli-number-v1` / `int-arith-v1` ELF sizes and syscall counts.

### Exact Disposition of the 9 Open Examples, Zero Legacy Fallback & Accurate Ledger Accounting (C1, H4)

Live audit of `aot/whole/examples/*.mah` against frozen `aot/trials/images.tsv`
(`H.guard(pin)` — **never modified**):

| Open Example | Current Compiler Arm (HEAD `795b5d18`) | Current ELF | Unified Pipeline Disposition |
|---|---|---|---|
| `inventory.mah` | Sealed `dense_loop` (1F) | 9,124 B | Covered natively (dense `i64` array + `for` loops) |
| `sensors.mah` | Sealed `dense_loop` (1F) | 9,690 B | Covered natively (dense `i64` array + nested `for`) |
| `survey.mah` | Sealed `dense_loop` (1F) | 9,191 B | Covered natively (dense `i64` array + `for` loops) |
| `dirty.mah` | **Untrialed legacy `emit.zig`** | 146,304 B | **Covered natively** (dense `bool` 1B array + nested `for`) |
| `frames.mah` | **Untrialed legacy `emit.zig`** | 145,920 B | **Covered natively** (dense `bool` 1B array + `for`) |
| `seating.mah` | **Untrialed legacy `emit.zig`** | 145,024 B | **Covered natively** (dense `bool` 1B array + `for`) |
| `interest.mah` | **Untrialed legacy `emit.zig`** | 143,640 B | **Covered natively** (`while` loop + scalar `f64`) |
| `oscillator.mah` | **Untrialed legacy `emit.zig`** | 144,480 B | **Covered natively** (`while` loop + scalar `f64`) |
| `random.mah` | **Untrialed legacy `emit.zig`** | 143,488 B | **Covered natively** (`while` loop + scalar `i64`) |

Every one of the 9 open examples compiles natively in the unified pipeline
(expected informational `RESCORE: open image changed since baseline: <name>`
notices from `aot/trials/gate.mah`; `aot/trials/images.tsv` stays untouched).

**Decision D1 (Locked — Option A, Zero Legacy Fallback, Bart 2026-12-30):**

- Remove `lower.zig`/`lift.zig`/`extent.zig`/`emit.zig` completely from
  `aot/whole/compile.zig` and delete all 50 legacy compiler/leaf files from
  `aot/whole/`.
- **Exact frozen `aot/trials/inventory.zig` constraints (verified `inventory.zig:116–142, 181, 184`):**
  1. `inventory.zig:181` ignores `aot/whole/reference/`; `inventory.zig:184`
     hard-opens **6 fixed paths** unconditionally: `aot_whole.zig`,
     `aot/machine.zig`, `aot/machine_x64.zig`, `src/x64.zig`,
     `aot/whole/leaf.ld`, and `build.zig`. All 6 files MUST remain present in
     the tree.
  2. `inventory.zig:116–142` requires a root `fn addTextLeaves` declaration in
     `build.zig` (otherwise fails with `error.MissingLeafBuild`) and seals two
     `build.zig` ledger rows: `build.standalone` (`ledger.tsv:88`, tokens
     between `"aot-tools"` and `"trial-tools"`) and `fn.build.addTextLeaves`
     (`ledger.tsv:1197`). Therefore we **keep an inert
     `fn addTextLeaves(_: *std.Build, _: *std.Build.Module) void {}` stub** in
     `build.zig`, remove its call site at `build.zig:288` and the deleted
     legacy leaf sources, and include **both** changed `build.zig` rows
     (`build.standalone` and `fn.build.addTextLeaves`) plus any changed
     `aot_whole.zig` rows (`--no-opt` CLI flag) in `unified-pipeline-v1`'s
     `seal.tsv` `covers`.
- **Accurate `ledger.tsv` debt accounting & carried untouched host infrastructure (H4):**
  - Deleting `ir.zig` and the 6 legacy embedded leaves reduces the
    `ledger.mah:84–109` summary (`ir.Inst`, `ir.Binary`, `ir.Test`, `ir.Term`,
    `ir.Library`, `ir.Builtin`, `leaf`) from `0 trialed, 93 untrialed` to
    **`0 untrialed language-lowering / IR operations`** (`0/0`).
  - Carried untouched host infrastructure remains transparently recorded as
    pre-existing untouched rows in `aot/trials/ledger.tsv` (never hidden or
    claimed as "0 raw untrialed rows"): `elf.publish` (`ledger.tsv:1983`) /
    `elf.alignLeaf`, untouched `src/x64.zig` (`x64.Assembler` at
    `ledger.tsv:3135` and non-sealed encoder decls), `aot/machine.zig`,
    `aot/machine_x64.zig`, untouched `aot_whole.zig` decls, `aot/whole/leaf.ld`,
    and untouched shared infra (`passes.zig`, `source_file.zig`, `census.zig`,
    `code_map.zig`). Every declaration created or modified by the unified
    pipeline IS covered in `unified-pipeline-v1`'s `seal.tsv` `covers`.
  - **Explicit seal inputs required by frozen `aot/trials/record.mah` & `history.mah`:**
    1. Post-cutover `candidate.tsv` matching the exact post-retirement source
       inventory and live ReleaseSafe `.zig-cache/aot-compile` SHA-256
       (`record.mah:144–150`).
    2. Committed `freeze.tsv` + immutable provider submission artifact history
       proving every submission post-dates `freeze.tsv` (`history.mah:49–72`).
    3. External attestation commit in `../aot-open-corpus` matching
       `private.sha256` (`history.mah:75–99`).
- **Exact 5 untrialed features that cleanly refuse (`UnsupportedOperation` with
  exact `op + line`) until dedicated future trials:**
  1. `io.write`
  2. `string.format`
  3. `pairs` / `ipairs` / `next`
  4. Varargs `...`
  5. `<close>` / `__close`

---

## Complete Consumer Migration Plan (C2)

Every existing consumer in the repository that currently imports, compiles, or
invokes any of the 116 retired files MUST be migrated in Slice 7:

1. **`aot.zig:7–21` (`build.zig:464–479` / `just aot-test`):** Retarget the 11
   retired legacy/test imports to `u_test.zig` (absorbing Phase 1 leaf unit
   tests), `dense_alloc_test.zig`, `cli_startup.zig`, `source_file.zig`, and
   wire `aot/check/arch_gate.zig` into both `just aot-test` and `just test`.
2. **`aot/blind/test_text.mah:70–103` (`justfile:254`):** Preserve the
   historical text-leaf control `.zig` sources strictly as trial-only fixtures
   under `aot/blind/text-controls/` (or `aot/whole/reference/`, ignored by
   `inventory.zig:181`) and retarget `aot/blind/test_text.mah` to them.
3. **`aot/whole/globals.zig:3–19`:** Extract `globals.zig` into a standalone
   reserved-names table (`pub const reserved = [_][]const u8{ ... };` with zero
   `ir.zig` import; covered in `unified-pipeline-v1` `covers`), and move
   unified global-cell tracking into `u_cfg.zig` / `u_proof.zig`.
4. **`aot/whole/cli_startup.zig:292, 316–325, 380–381`:** Remove the 18-line
   `pub fn compile(...)` wrapper and update its in-file tests to exercise
   `emitArgvUtf8Prelude` directly (and empty-script ELF emission via
   `u_compile.compile` in `u_test.zig`).
5. **`aot/cost/test_source.mah:173–177`:** Verify `require("aot.whole.test")(root)`
   and all cost/witness harnesses (`aot-source-test`) remain green after
   cutover, including whole-script refusal diagnostics and unchanged offline
   witness selection.
6. **`aot/whole/test.mah`:**
   - **Move to `aot/whole/test_deferred_untrialed.mah`:** ONLY the test cases
     requiring the 5 untrialed features (`io.write`, `string.format`,
     `pairs`/`ipairs`/`next`, varargs `...`, `<close>`/`__close`), paired with
     explicit refusal assertions in `test.mah` verifying each refuses cleanly
     with `<file>:<line>: UnsupportedOperation`.
   - **Explicitly preserve in `aot/whole/test.mah`:** pass-control tests
     (`--disable=*`, `--report-passes` at `:617–637`), stress-cycle tests
     (`:289–309`, handled cleanly via bounded enclosing-scope region lifetimes),
     builtin-write refusal checks (`_G` loop at `:769–780`, updating
     `ipairs`/`pairs`/`next` consistently with Option A refusal), and promote
     `:784–785` (`x ^ x`, `x ^ 17`) from legacy refusal to exact VM parity now
     that pinned `pow` is supported!

---

## Hard Mechanical Gates Enforced in `just aot-test` & `just test` (Zero Prose-Only Rules)

### 1. External AST Architecture Gate (`aot/check/arch_gate.zig`, H5)

Lives **outside `aot/whole/`** at `aot/check/arch_gate.zig` (so frozen
`aot/trials/inventory.zig` does not inventory it) and is wired into BOTH
`just aot-test` and `just test`. Using `std.zig.Ast`, it parses `aot/whole/*.zig`
and enforces an **explicit multi-stratum acyclic stage-import DAG +
reachability check**:

1. **Single-pipeline reachability & complete `compile.zig` frontend allowlist:**
   - `aot/whole/compile.zig` may import ONLY its complete frontend/infra
     allowlist (`std`, `../../src/diag.zig`, `../../src/gc.zig`,
     `../../src/parser.zig`, `../../src/compiler.zig`,
     `../../src/nativegen_mcode.zig`, `passes.zig`, `globals.zig`,
     `source_file.zig`, `elf.zig`, `u_compile.zig`; `output.zig` is removed) and invokes
     exactly **one** compile entry (`u_compile.compile`).
   - Exactly two modules under `aot/whole/` may declare `pub fn compile(...)`:
     `compile.zig` (public entrypoint) and `u_compile.zig` (sole pipeline
     orchestrator).
2. **Strict multi-stratum acyclic stage-import DAG (`u_cache` strictly earlier than `u_avx2`):**
   - Stratum 0: `u_cfg.zig`
   - Stratum 1: `u_proof.zig`
   - Stratum 2: `u_layout.zig`
   - Stratum 3: `u_plan.zig`
   - Stratum 4: `u_cache.zig` (owns `CheckedAsm`, re-exports `Reg`/`Xmm`/`Label`/`Cond`, bridges to allowlisted Phase 1 leaves)
   - Stratum 5: `u_avx2.zig` (imports `u_cache.zig` strictly downward — zero direct `x64.zig` or `rt.raw` imports!)
   - Stratum 6: `u_fault.zig`, `u_rt.zig`, `u_ops.zig`, `u_table_emit.zig`, `u_call_emit.zig`, `u_ctrl_emit.zig`, `u_vec.zig` (may import strata `<= 5` only; no horizontal imports — same-stratum runtime targets such as `u_vec`'s shared container-grow helper in `u_rt` are passed in as typed runtime labels from the Stratum 7 orchestrator `u_emit.zig`!)
   - Stratum 7: `u_emit.zig` (top-level emission orchestrator + dead-runtime elimination)
   - Stratum 8: `u_compile.zig` (sole pipeline orchestrator)
   - No unlisted compiler module or duplicate stage file may exist under
     `aot/whole/*.zig` outside this DAG + shared infra + the 10 allowlisted
     Phase 1 leaf files + `*_test.zig`.
3. **Raw `x64.Assembler`, `elf.zig:9`, raw byte-writer & test-only separation:**
   - **Production modules:** Hard-fail if ANY non-test file under `aot/whole/`
     other than `u_cache.zig`, the 10 allowlisted Phase 1 leaf runtime files
     (`cli_startup.zig`, `cli_print_rt.zig`, `cli_print_float.zig`,
     `cli_print_powers.zig`, `cli_number_parse.zig`, `cli_number_exact.zig`,
     `cli_number_powers.zig`, `cli_arith_mod.zig`, `cli_arith_gap.zig`,
     `dense_alloc.zig`), and carried `elf.zig:9` (`elf.alignLeaf`, untouched
     host infra — callable ONLY by `u_cache.zig`, never by any other `u_*.zig`!)
     imports `../../src/x64.zig`, imports transitive raw assembler wrappers
     (`../machine_x64.zig` outside trusted boundaries), calls `cli_print_rt.raw`,
     or calls `elf.alignLeaf`.
   - **Test-only modules (`*_test.zig`, e.g., `dense_alloc_test.zig:5`,
     `u_test.zig`):** Separated into an explicit test-only allowlist so unit
     tests can instantiate `x64.Assembler` directly to test leaf codegen
     without weakening production isolation!
4. **Structural bug-class bans:** Hard-fail on any `[256]` array type, `u256` /
   `StaticBitSet(256)` register mask, `@as(u8, ...) * ...` byte-offset multiply,
   or unguarded `unreachable` outside `comptime` / `test` blocks in
   `aot/whole/u_*.zig`.
5. **BOTH Positive & Negative Fixture Tests (H5):** `aot/check/arch_gate.zig`
   includes:
   - **Positive fixtures** mirroring the exact planned 9-stratum DAG (`u_avx2 -> u_cache`, `compile.zig` frontend allowlist, `elf.zig:9`, `dense_alloc_test.zig:5`) proving valid architecture passes cleanly.
   - **Negative fixtures** feeding synthetic violating ASTs (second `compile()` arm, unauthorized `x64.zig` import, `u_emit` calling `rt.raw` or `elf.alignLeaf`, `[256]` array, reachable `unreachable`, stratum inversion / cyclic stage import) proving every single rejection fires!

### 2. True `opaque {}` `CheckedAsm` Encapsulation & Full Edge/Flag/Leaf Semantics (`u_cache.zig`, C3)

Zig 0.17 has **no private struct fields** (`langref.html:14793`). Therefore
`u_cache.zig` uses Zig's genuine **`opaque {}`** type so callers literally
cannot access `.raw`, `@field(..., "raw")`, or any internal cache field at
compile time:

- **True `opaque {}` public API:**
  - `pub const CheckedAsm = opaque { ... };`
  - Inside `u_cache.zig` ONLY, private `const Impl = struct { raw: x64.Assembler, cache: RegCache, eflags: EflagsState, ... };` is cast via `@ptrCast(@alignCast(self))`. No internal field is visible or addressable from any caller module!
  - `u_cache.zig` re-exports value-only `Reg`, `Xmm`, `Label`, `Cond` enums so
    no other `u_*.zig` module (including `u_avx2.zig`) ever imports `x64.zig`.
- **Complete emission-class cache & flag semantics:**
  1. **Ordinary register-writing instructions:** Every instruction method on
     `CheckedAsm` (`movRegImm64`, `movRegReg`, `movRegMem`, `addRegReg`,
     `imul`, `idiv`, `cmp`, `test`, `movsd`, VEX/AVX2 ops via `u_avx2`, etc.)
     updates/invalidates `.rax`/`.rdx`/cached-GPR/XMM tracking AND `eflags`
     validity automatically according to the instruction's exact ISA effect.
  2. **Explicit `EFLAGS` tracking & `jcc` taken-edge vs fallthrough-edge reconciliation:**
     - `CheckedAsm` tracks whether `EFLAGS` is currently live (set by `cmp`/
       `test`/flag-setting ALU, cleared by any flag-clobbering op).
     - Before emitting an unconditional `jmp`, `call`, `tailCall`, `ret`, or
       loop back-edge, callers call `reconcileEdge(target_state)` which flushes
       all dirty cached regs live across the edge.
     - For conditional **`jcc(cond, taken_label)`**:
       - Direct `jcc` to `taken_label` is legal **only when the complete
         outgoing physical state** (every live register location, tag state,
         AND dirty mask — not merely an empty dirty mask!) already satisfies
         `taken_label`'s entry contract.
       - Whenever the outgoing physical state differs from `taken_label`'s
         entry contract — **even when the dirty mask is empty** (e.g., clean
         values residing in different physical registers or needing reload into
         pinned loop-header homes) — `CheckedAsm` emits the required edge
         shuffle/reload/spill either via flag-preserving `mov` instructions
         before `jcc` / before `cmp`/`test`, OR via an inverted `j!cc` over a
         cold taken-edge reconciliation bridge (`reconcileEdge(taken_state);
         jmp taken_label`) while preserving `EFLAGS` and the fallthrough edge's
         live cache.
       - `CheckedAsm.bindLabel(lbl)` verifies in Debug/ReleaseSafe that every
         predecessor edge reconciled to `lbl`'s expected entry state and sets
         the active cache state to `lbl`'s entry state (never inheriting stale
         `.rax`/`.rdx` from a lexically adjacent block).
  3. **`syscall` clobber mask:** `CheckedAsm.syscall(nr)` flushes dirty regs
     needed across the syscall and unconditionally invalidates the exact Linux
     x86-64 syscall clobber set (`rax`, `rcx`, `r11`, `EFLAGS`, plus memory
     aliases if the syscall mutates user memory).
  4. **Closed leaf adapters (ZERO generic `emitSealedLeaf(comptime func)`):**
     `u_cache.zig` exposes ONLY fixed named adapters (`emitArgvPrelude`,
     `emitPrintRt`, `emitPrintFloat`, `emitNumberParse`, `emitArithMod`,
     `emitDenseAlloc`, `alignLeaf64`). Every adapter **flushes all dirty cached
     registers to their stack/frame homes BEFORE** invoking the leaf (never
     invalidate-only, which would silently drop dirty values!), emits the leaf,
     and invalidates its static clobber mask afterward.
  5. **Unconditional dirty-spill on eviction:** `evict(reg)` unconditionally
     spills dirty cached `i64`/`f64` values (`skip_spill` does not exist).

### 3. Staged Shared Differential Fuzzer (`tools/fuzz_jit.py` -> Mahina/Zig, Rule #1, H9)

`tools/fuzz_jit.py:3725–3742` registers **11 shapes**: `general`, `frames`,
`glue`, `multret`, `memory`, `closures`, `long`, `strings`, `aliases`,
`mutate`, `regions` (4,171 LOC + `tools/test_fuzz_jit.py`). Note that
`fuzz_jit.py`'s existing `memory` (`:847–865`), `closures` (`:1029–1033`), and
`Aliases` (class at `:1323`, lines `:1428–1429`) emit `pcall`/`coroutine` unconditionally, which would
cause AOT to refuse every seed if ported verbatim without a profile flag!

- **Stage 1 (Required before `unified-pipeline-v1` Gate 5A):**
  - Build the shared Mahina/Zig fuzzer runner + oracle (`tools/fuzz.mah` +
    Zig generator/worker binary) supporting seed replay (`--seed`, `--shape`,
    `--show`), timeouts, hang/signal detection, and `--aot <aot-compile>`.
  - Add `--no-opt` to `aot_whole.zig:11–49` (covered in `unified-pipeline-v1`
    `covers`) so `--aot` runs the 3-way differential oracle:
    `tier-0 VM == AOT(--no-opt) == AOT(full-opt)` (byte-identical `stdout`,
    `stderr` including `stack traceback:`, and `exit_code`).
  - Migrate the AOT-relevant shapes (`memory`, `closures`, `multret`, `long`,
    `strings`, `aliases`, `mutate`, `regions`) with an explicit **AOT-compatible
    profile flag** (`--profile=aot`, omitting untrialed `pcall`, metamethods,
    and `coroutine` constructs so seeds compile and execute natively in AOT,
    while keeping full JIT-mode shapes intact when run without `--profile=aot`),
    AND add **3 AOT-targeted shapes** covering all 9 audited bug families:
    - `aot_arith_edge` (`F1`, `F6`, `F9`)
    - `aot_records_tables` (`F2`, `F3`, `F4`, `F8`)
    - `aot_closures_vec` (`F2`, `F5`, `F7`, `F8`, `F9`)
  - **Crisp Gate Metrics (frozen during Stage 1):** Freeze literal per-family
    quotas and the exact reachability-witness protocol in Stage 1 before
    scoring. Require `>= 10,000` **distinct, admitted &
    executed** programs (deduplicated by source hash, with a fixed minimum
    executed-seed floor per bug family `F1`–`F9` and per-family reachability
    witnesses confirming the targeted codegen paths actually executed); track
    independently-expected untrialed refusals separately; treat **any**
    compiler panic, binary crash/signal, timeout, truncated output, or
    unexpected refusal as a **hard failure**; bind the report to the exact
    candidate binary SHA-256.
  - Wire a fast deterministic fixed-seed subset directly into `just aot-test`.
- **Stage 2 (Immediate post-seal follow-up):** Migrate remaining JIT-only
  shapes (`general`, `frames`, `glue`), verify full seed-replay, `--variants`,
  and keyframes parity (`tools/fuzz_jit.py:3740–3742, 3998–4025`) +
  `tools/test_fuzz_jit.py`, retarget `just fuzz`, and delete
  `tools/fuzz_jit.py` + `tools/test_fuzz_jit.py`.

---

## Module Map & Single-Responsibility Boundaries (Split by Data Ownership, H6)

All unified modules sit flat under `aot/whole/` (forced by frozen
`inventory.zig`), split cleanly by **data ownership** across the strict
9-stratum DAG:

| Stratum | File | Target LOC | Single Responsibility / Data Ownership |
|---:|---|---:|---|
| 0 | `u_cfg.zig` | ~650 | Bytecode decoding, dynamic register tables (zero `[256]` cap), basic blocks, dominators, natural loop tree, **pre-SSA per-activation & close-edge upvalue cell promotion**, open-span (`all_results`) descriptors, source-line spans. |
| 1 | `u_proof.zig` | ~2,400 | Single monotone abstract interpreter & fixed-point solver (doc 93:109–146 budgets): kind/tag bitmasks, exact constants, overflow-checked `i64` intervals, upvalue cell version summaries, call-graph SCCs (<=8 guarded targets), uniform `propagateStore`, interprocedural init-before-read & must-present fields, escape/alias graph, compiler-hoisted base invalidation across inline stores/rehash/grow & may-grow calls, and 100% static lifetime classes (bounded region cycles accepted; unbounded cyclic churn refused with `UnprovedTableLifetime`). |
| 2 | `u_layout.zig` | ~700 | Storage & representation selection from frozen proof facts: scalar `i64`/`f64`/`bool`, string handles, closed-shape AoS & hot/cold records (`u32` byte offsets, canonical field-ID remapping), dense 1B `bool` / 8B `i64`/`f64` arrays, boxed9 dense arrays, and 18 B/slot AVX2 SwissTable dynamic tables (+ 6-slot inline micro-tables). |
| 3 | `u_plan.zig` | ~1,400 | Single typed lowering plan + post-rewrite `verify()` checker: bounded hot-loop inlining (with logical caller-chain frames), tail-call jump lowering, guarded <=8-target dispatch, preheader all-int loop versioning, loop-invariant hoisting, exact reciprocal div/mod constants, and RAW/WAR/WAW-verified 4-wide AVX2 loop plans (`--no-opt` disables optional transforms while emitting the exact same plan IR). |
| 4 | `u_cache.zig` | ~750 | True `opaque {}` `CheckedAsm` encapsulation owning `x64.Assembler` + `RegCache` + `EFLAGS` tracker + dynamic spill-frame allocator + flushing closed Phase 1 leaf adapters + `reconcileEdge(...)` / `jcc` edge bridging / `syscall` clobber mask; re-exports `Reg`/`Xmm`/`Label`/`Cond`. |
| 5 | `u_avx2.zig` | ~900 | Pure VEX / AVX2 / SSE2 instruction encodings calling `*CheckedAsm` typed XMM/YMM emitters (strictly below `u_cache`, zero `x64.zig`/`rt.raw` imports). |
| 6 | `u_ops.zig` | ~1,300 | Scalar value & math emission via `*CheckedAsm`: int/float/tagged arith, exact mixed int/float `for_prep`/`for_loop`, rounded `math.floor`/`ceil`, `abs`/`min`/`max`/`sqrt`, pinned `pow`, exact `<<`/`>>`/`~>>`, strict bitwise float rejection, comparisons (preserving blame order), strings & equality, `tonumber(s [, base])`, `error(msg)`, `assert`. |
| 6 | `u_table_emit.zig` | ~1,100 | Container emission via `*CheckedAsm`: closed-shape record fields & presence masks, dense 1B/8B arrays, boxed9 & SwissTable `get_index`/`set_index`/`get_index2`/`set_index2`/`set_list` (incl. `all_results`), VM-equivalent logical `#t` border, loop-scratch reset, unique-owner drop, and region release. |
| 6 | `u_call_emit.zig` | ~950 | Call/closure/frame emission via `*CheckedAsm`: closure creation & chunked capture-cell allocation, guarded <=8-target dispatch preserving `.rdi`, register-packed multi-returns, capacity-checked `u32` open-span `all_results` forwarding past caller window, tail-call jumps, and 3-axis stack-overflow guard. |
| 6 | `u_ctrl_emit.zig` | ~650 | Block/branch/loop-control emission via `*CheckedAsm`: conditional/unconditional jumps with `jcc` taken/fallthrough reconciliation, loop preheaders, all-int loop versioning dispatch, back-edge reconciliation, and selective `cmov`. |
| 6 | `u_vec.zig` | ~1,000 | 4-wide strict IEEE-754 AVX2 loop emitter consuming `u_plan`'s verified `VecLoopPlan` (no re-checking eligibility; zero FMA/reassociation; RAW/WAR/WAW alias guard, fault-order & overflow-safe bounds, explicit scalar bailout schedule, shared scalar container-grow helper). |
| 6 | `u_rt.zig` | ~2,100 | Shared on-demand runtime kernels: 64 B stable `TableHdr`, monotonic `TableArena` chunked slabs (no `mremap` on pointer-bearing slabs), 18 B/slot AVX2 SwissTable probe/insert/delete/rehash, boxed9 dense grow & VM-equivalent logical border `#t`, pinned exact `rt_pow_f64` (`fmath.powRuntime` bit-exact), base-`2..36` `tonumber`, closure/capture-cell chunked slabs, `arg[i]` loader. |
| 6 | `u_fault.zig` | ~500 | Single diagnostic & traceback emitter: exact `src/interp.zig` error messages & blame order, `r11` line stamping before every faulting op, stack-overflow fault with failed-push blame, and multi-frame / inlined / tail-call `stack traceback:` matching `src/interp.zig:3887–3930` & `src/repl.zig:592–612`. |
| 7 | `u_emit.zig` | ~900 | Thin top-level driver over Stratum 6 emitters, function prologues/epilogues, constant-span deduplication, and dead-runtime elimination (`RuntimeUsage`). |
| 8 | `u_compile.zig` | ~160 | Sole pipeline orchestrator (`u_cfg -> u_proof -> u_layout -> u_plan -> u_emit`), `Failure` formatting, `--no-opt` / pass-report hooks (`Options`). Does NOT publish ELFs (`compile.zig` owns `elf.publish`). |
| test | `u_test.zig` | ~1,200 | Unit tests covering CFG (`>256` regs), proof invariants, layout (`>=16` fields), `CheckedAsm` edge/flag/leaf flush semantics (including a clean-but-different-location diamond/backedge fixture verifying non-dirty edge shuffles/reloads), AVX2 encodings, runtime helpers, and leaf tests migrated from retired `cli_*_test.zig`. |

*(Plus external architecture gate **`aot/check/arch_gate.zig`** ~350 LOC outside `aot/whole/`.)*

### Concrete Retirement List (116 Files, ~60,579 LOC Deleted)

Deleted from `aot/whole/` and removed from `aot/trials/ledger.tsv` atomically
on `unified-pipeline-v1` seal (historical `aot/trials/records/*/seal.tsv`,
`aot/trials/images.tsv`, and all 6 hard-opened fixed paths in
`inventory.zig:184` remain intact):

- **Phase 1F `dense_loop*` (21 files, 4,319 LOC):** all 21 `dense_loop*.zig`.
- **Phase 2A `record_shape*` (9 files, 5,594 LOC):** all 9 `record_shape*.zig`.
- **Phase 2B `call_closure*` (8 files, 11,901 LOC):** all 8 `call_closure*.zig`.
- **Phase 2C `table_fallback*` (8 files, 9,746 LOC):** all 8 `table_fallback*.zig`.
- **Phase 3 `cross_call_loop*` (10 files, 17,968 LOC):** all 10 `cross_call_loop*.zig`.
- **Phase 1B–1D top-level mini-compilers (10 files, 1,566 LOC):**
  `cli_print.zig`, `cli_print_test.zig`, `cli_number.zig`,
  `cli_number_emit.zig`, `cli_number_test.zig`, `cli_arith.zig`,
  `cli_arith_emit.zig`, `cli_arith_fault.zig`, `cli_arith_ops.zig`,
  `cli_arith_test.zig` (plus removing `compile()` from `cli_startup.zig`).
- **Untrialed legacy compiler & text-leaf files (50 files, 9,485 LOC):**
  `abi.zig`, `allocation.zig`, `arg_text.zig`, `bits.zig`, `calls.zig`,
  `counted.zig`, `decimal.zig`, `emit.zig`, `environment.zig`, `extent.zig`,
  `facts.zig`, `faults.zig`, `fill.zig`, `heap.zig`, `identity.zig`, `ir.zig`,
  `iteration.zig`, `library.zig`, `lift.zig`, `lower.zig`, `machine.zig`,
  `math.zig`, `number.zig`, `order_flow.zig`, `output.zig`, `power.zig`,
  `ranges.zig`, `reduce.zig`, `registers.zig`, `roots.zig`, `shortest.zig`,
  `significant.zig`, `startup.zig`, `storage.zig`, `stream.zig`,
  `summaries.zig`, `table_extent.zig`, `table_order.zig`, `table_probe.zig`,
  `table_storage.zig`, `tables.zig`, `text_hash.zig`, `typed.zig`, `utf8.zig`,
  and the 6 `aot/whole/reference/*.zig` files (historical text-leaf control
  copies preserved under `aot/blind/text-controls/` for `test_text.mah`;
  `aot/whole/leaf.ld` kept untouched and `fn addTextLeaves` kept as an inert
  stub in `build.zig` for frozen `inventory.zig:116–142, 184`).

---

## Core Design Invariants (Eliminating All 78 Audited Bugs Structurally)

Every single finding in `/home/bart/Projects/aot-sealed-audit/REPORT.md`
(`TODO:5335..5337`, `C1–C33`, `H1–H35`, `M1–M5`, `L1–L2` = **78 items**: **75
live repros + 1 shadowed + 2 latent**) maps to one of **9 orthogonal root-cause
families**, each eliminated by a hard structural invariant verified against
tier-0 VM semantics (H7):

| Family | Count | Audited IDs (100% of `REPORT.md`) | Exact Structural Invariant in Unified Pipeline |
|---|---:|---|---|
| **F1. Register / Tag / Spill Cache Aliasing** | 5 | `TODO:5336`, `C1`, `C2`, `C3`, `H26` | **True `opaque {}` `CheckedAsm` (`u_cache.zig`) + `arch_gate.zig` + `EFLAGS`/`reconcileEdge`/leaf flush.** Callers literally cannot touch `.raw` or import `x64.zig`/`rt.raw`; every register-writing op updates cache/flags automatically; `jcc` reconciles taken vs fallthrough edges without clobbering `EFLAGS`; `syscall` applies exact `{rax, rcx, r11, EFLAGS, mem}` clobber mask; closed leaf adapters **flush dirty regs BEFORE** calling leaves; `evict()` spills dirty `i64`/`f64` unconditionally; `.arg_get` and dynamic producers always verify/materialize runtime tags even in int-versioned loops. |
| **F2. Fixed Caps, Narrow-Int Math & Spill Sizing** | 6 | `TODO:5335`, `C9`, `C11`, `C27`, `C28`, `H35` | **AST-banned `[256]` reg arrays, `u256` masks & `u8` offset muls; dynamic spill & open-return frames.** Per-reg tables/bitsets size dynamically to `proto.num_registers` (`u16`); field/record/slab byte offsets compute in `u32`/`usize` via checked `std.math.mul`; call/return spill slots size dynamically below runtime state; open-return `ret`/`call` uses capacity-checked `u32` dynamic count extending past caller window (`src/interp.zig:14554–14564, 15143–15201`). |
| **F3. Escape, Alias, Ownership & Static-Lifetime Soundness** | 10 | `C8`, `C15`, `C19`, `C24`, `C25`, `C29`, `C30`, `C31`, `H8`, `H19` | **Uniform `propagateStore` + non-relocating slabs + full hoisted-base invalidation + static region cycles.** (1) Every mutator (`set_field`, `set_index`, `set_index2`, `set_list` incl. duplicates & `all_results`, `set_upval`, `ret`, `call`) calls `propagateStore(dst, key, val)`; (2) `storage == .stack_scratch` is strictly disjoint from `dynamic_grow`; (3) `mremap` is **forbidden** on any slab whose element addresses escape (chunked non-moving `TableArena`/`SlabChain` for pointer-bearing records/closures); (4) **Compiler-hoisted array/table base pointers are invalidated across BOTH inline stores/rehash/grow AND any may-grow call**; (5) Inline AoS value-copy is legal only when the record has no second live alias or mutable ref readback; (6) `drop_on_overwrite` requires proven unique ownership; (7) **Static-lifetime cycles (`aot/whole/test.mah:289–309`):** bounded enclosing-scope / per-program region cycles (`p.self = p; t[i] = p`) are accepted and freed together at region/program exit under 100% static lifetimes (zero tracing GC), whereas **unbounded dynamic-churn cycles** (cyclic graphs discarded/overwritten per loop iteration) refuse cleanly with `UnprovedTableLifetime`. |
| **F4. Sparse Holes, Array `#t`, Init-Before-Read & Presence** | 15 | `TODO:5337`, `C16`, `C17`, `C20`, `C22`, `C23`, `H2`, `H3`, `H4`, `H5`, `H13`, `H17`, `H18`, `H25`, `H32` | **Per-slot presence + real empty `{}` + VM-equivalent logical `#t` border + separated capacity vs visible length.** (1) Closed-shape fields carry presence bits unless proven must-assigned on *every* path from `new_table` to *every* read (interprocedurally, never read before first write); `unifyShapes` remaps field facts by canonical symbol ID; (2) Empty `{}` is a valid non-NULL `TableHdr` (`#` = 0, unique identity, upgradable without `unreachable`); (3) **Separate reserved capacity from visible length** so pre-fill reservation never publishes uninitialized elements before writes commit (including on early `break`/`return`/fault!) and updates visible length via `max(old_len, written_end)`; (4) Unboxed presence-free dense arrays require unconditional dense-append `1..len+1` with non-nil values and no `nil` overwrites; (5) **VM-equivalent logical `#t` extent/placement (`src/table.zig:758–809`):** maintain VM-equivalent logical array/hash border placement independently of physical SwissTable bucket layout (tracking exact logical array extent so binary-search border `#t` returns identical results to `src/table.zig:758–809` even on sparse arrays with holes or `nil` overwrites); (6) Loop-local `new_table` is a summary site; scratch reuse requires non-escape AND unconditional `emitReset` even when `map_bytes == 0`. |
| **F5. Pre-SSA Upvalues, CFG Merges & Single Fact Lattice** | 12 | `C7`, `C14`, `H6`, `H7`, `H9`, `H14`, `H15`, `H16`, `H29`, `H30`, `H33`, `L2` | **Per-activation & close-edge upvalue cell identity + single lattice + real tuple keys.** (1) Promote `in_stack` captured locals to explicit cells in `u_cfg.zig` *before* dataflow with **per-activation/re-entry and `close_upvalues`-edge cell identity** and versioned effect invalidation (`docs/design/93-whole-program-inference.md:118–141`) — never read flow-sensitive `cur_tags` or static builtin resolution for captured locals, and return each fresh cell handle directly from the allocator (never `slab.length - 1` across recursion); (2) One `FactLattice` drives legality, `u_plan.verify()`, and emission (zero `check` vs `typeOf` split, AST-banned reachable `unreachable`); array-phi joins union element kinds (upgrading mixed `int|float` sites to boxed9 rather than `@ctz(sites)`); loop `const_step` requires agreement across all CFG reaching defs; (3) Nested records key by `(shape_id, field_sym_id)` (never `"a.b"` string concat); (4) Calls overwrite `RegFact` across **all** destination slots, and statement calls (`want == 0`) write no value slot; (5) Guarded closure dispatch preserves `(fn_ptr, env_ptr)` in `.rdi` uniformly without widening valid closures to `nil`. |
| **F6. Exact Numeric, Math, Bitwise, Shift & `for`-Loop Semantics** | 12 | `C10`, `C12`, `C18`, `C21`, `H1`, `H12`, `H21`, `H22`, `H23`, `H27`, `H34`, `L1` | **Single `u_ops.zig` matching tier-0 VM source bit-for-bit.** (1) **`for_prep`/`for_loop` (`src/arith.zig:253–280`, `src/interp.zig:16000–16025`):** check `forStepIsZero` (`0` / `±0.0`, `NaN` is not zero), `forStepAscending` (`0 < step`, `NaN` counts downward), `forFirstIndex` (**integer loop iff BOTH `init` and `step` are `i64` — `limit` may be `f64`**, e.g., `for i = 1, 2.5, 1`!). For `i64` loops with `f64` `limit`: `NaN` limit -> 0 iterations; compare `Value.int(idx)` vs `Value.float(limit)` via exact `compareNumeric` (or exact preheader clamp: ascending `limit >= 2^63 -> INT64_MAX`, else `floor(limit)` if `>= init`; descending `limit < -2^63 -> INT64_MIN`, else `ceil(limit)` if `<= init`), and terminate cleanly on `@addWithOverflow(idx, step)` (`src/interp.zig:16003–16008`) — identically using exact unsigned backedge count `u64` (`step > 0`: `(u64)(eff_limit -% init) / (u64)step`; `step < 0`: `(u64)(init -% eff_limit) / (0 -% (u64)step)`; e.g., `10 -> 1` by `-2` = 4 backedges = 5 iters; `INT64_MIN` step = `u64` `2^63`, zero signed overflow!). Float `for_prep` validates numeric inputs, handles `NaN`/descending loops, and never strips `nil` on fractional indices; (2) **`math.floor`/`ceil` (`src/stdlib/math.zig:89–103`):** apply `@floor`/`@ceil` first, then convert the **rounded** result to `i64` only when `floatToIntValue(rounded)` succeeds (`[-0x1p63, 0x1p63)` finite); (3) **Pinned exact `pow` (`src/fmath.zig:19–27`):** bit-exact match to `std.math.pow(f64, x, y)` under `@setFloatMode(.strict)` (no integer truncation, no libm drift); (4) **Exact `sar` (`src/arith.zig:228–245`):** `n >= 63 -> x >> 63` (sign fill `-1`/`0`), `0 <= n < 63 -> x >> n`, `n <= -64 -> 0`, `-63 <= n < 0 -> @bitCast(@as(u64, @bitCast(x)) << @intCast(-n))` (never negates `INT64_MIN`); (5) Bitwise ops strictly reject non-exact floats (`"number has no integer representation"`); (6) Interval addition checks `i64` overflow before preserving `non_neg`/`pos`; (7) Uniform `opReadsReg` helper eliminates `sins.c` vs `sins.b` bugs. |
| **F7. AVX2 Vectorization Preconditions & Shared Grow** | 4 | `C4`, `C5`, `C6`, `H31` | **Complete RAW/WAR/WAW + fault-order + bounds + explicit bailout schedule (`u_plan.zig` + `u_vec.zig`).** (1) Alias guard checks **RAW, WAR, and WAW** dependences across all 4 lanes (forbidding `diff_elems == 0` when write precedes read, and requiring strict no-overlap or safe distance `>= 4` across every pair of memory accesses; matching `cross_call_loop_vec.zig:549–576`); (2) **Fault & partial-commit ordering:** vector loop runs ONLY when all in-loop ops are proven non-faulting over the verified vector trip range (so a fault at lane `k` never leaves lanes `k+1..3` partially committed); (3) Complete overflow-safe preheader bounds (`init >= 1 - min_off` checked without signed wrap, upper bound + `step == 1` + exact remaining scalar epilogue); (4) Reduction kind (`i64` vs `f64`) frozen from pre-promotion IR types; (5) Explicit bailout schedule jumps cleanly to the exact scalar loop on any failed preheader guard; (6) Vector preheader grow calls the shared scalar `tableEnsureDense` helper (preserving index `0`, full `ext_size`, sparse entries, and exact `hdr_arr_live`). |
| **F8. Value Tags, Builtin Sentinels, Strings & Open Multi-Returns** | 9 | `C13`, `C26`, `C32`, `C33`, `H10`, `H11`, `H20`, `H24`, `H28` | **First-class strings, tagged builtin namespaces, exact key read/write rules, capacity-checked open-window `all_results`.** (1) Strings always carry real `(ptr, len)` / handle representation supporting `==`, joins, `all_results`, truthiness, and `arg[i]`; (2) Builtin namespaces (`math`, `arg`, etc.) are tagged namespace values (never NULL `0` dereferenced by `#math` or `math[k]`); (3) Every `get_field`/`get_index`/`set_index` and intermediate of `get_index2`/`set_index2` checks `tag == table` unless statically proven table-only; **exact key semantics (`src/table.zig:170–180, 443–450`)**: `nil` and `NaN` key **reads** return `nil`, while `nil` and `NaN` key **stores** fault (`"table index is nil"` / `"table index is NaN"`) across ALL representations (including `slot_tuple` and `stride == 0`); (4) `tonumber(true)` returns `nil`; (5) **Capacity-checked open multi-returns (`src/interp.zig:14554–14564, 15181–15201`)**: `all_results` carries a `u32` dynamic count that can extend past the caller's fixed register window; **every placement/copy into the open span runs a checked capacity check first** (raising `"stack overflow"` cleanly if exceeding the VM register-slot bound), forwarding exact counts into `call`/`ret`/`set_list`, nil-padding fixed-arity destinations, and performing ordered copies without static `max_rets` padding or compile-time `set_list` panics. |
| **F9. Fault Parity, Stack-Overflow Guard, Builtins & Tracebacks** | 5 | `M1`, `M2`, `M3`, `M4`, `M5` | **Single `u_fault.zig` + 3-axis stack-overflow guard.** (1) Exact `src/interp.zig:3887–3930` & `src/repl.zig:592–612` traceback & frame naming (anonymous functions, logical frames preserved across inlining, tail-call markers, `r11` line stamped before every faulting op); (2) **Complete 3-axis stack-overflow guard (`src/interp.zig:14535–14564`)**: bounds **all three** resources — logical call depth, VM register-slot stack usage (incl. open multi-return extensions), AND host native stack bytes — preserving logical frames and failed-push blame even after inlining or tail-call lowering, raising `"stack overflow"` cleanly instead of `SIGSEGV`; (3) `math.min`/`max` type-check all arguments; `tonumber(s, base)` implements bases `2..36`; `error(msg)` prints runtime `msg`; binary arith/cmp blame order matches tier-0 (`lhs` first, `.gt`/`.ge` unswapped). |

*(Verification: `5 + 6 + 10 + 15 + 12 + 12 + 4 + 9 + 5 = 78` items = `3 TODO + 33 C + 35 H + 5 M + 2 L`, 100% of `REPORT.md`.)*

---

## Performance Preservation Plan

Consolidation targets preserving all measured performance wins from Phases 1–3
inside the ONE unified pipeline (verified via `just aot-test` + the O(1)
3-cohort chronological regression sample, rather than exhaustive O(N) re-timing
of all historical holdouts):

| Prior Cohort | Winning Mechanism | Exact Home in Unified Pipeline |
|---|---|---|
| `cli-startup-v1` (1A) | ~830 B ELF, UTF-8 argv validator, 0 extra syscalls | `cli_startup.zig` leaf + `u_emit.RuntimeUsage` dead-runtime elim |
| `cli-print-v2` (1B) | 4 KiB buffered stdout, deduped literal spans, split float powers | `cli_print_rt/float/powers.zig` leaves + `u_emit.zig` span dedup |
| `cli-number-v1` (1C) | Exact fast-path decimal/hex `tonumber`, zero heap allocs | `cli_number_parse/exact/powers.zig` leaves, emitted on-demand |
| `int-arith-v1` (1D) | Unboxed `i64` fast paths, exact `cli_arith_mod` float `%` | `u_ops.zig` + `cli_arith_mod/gap.zig` leaves |
| `dense-alloc-v1` (1E) | `mmap`/`mremap` + `MADV_HUGEPAGE` (`>=2 MiB`) / `MADV_POPULATE_WRITE` (`>=64 KiB`) + immediate `munmap` | `dense_alloc.zig` leaf via `u_cache` closed adapter for scalar dense arrays |
| `dense-loop-v1` (1F) | Unboxed 8B `i64`/`f64` & 1B `bool` streams, hoisted base/len, bounds elim | `u_layout.zig` + `u_plan.zig` + `u_table_emit.zig` |
| `record-shape-v1` (2A) | Closed-shape AoS, hot/cold split for wide records, scalar replacement | `u_proof.zig` + `u_layout.zig` + `u_table_emit.zig` |
| `call-closure-v1` (2B) | Lifetime-only capture cells & chunked slabs, guarded <=8-target dispatch, register-packed multi-returns, tail-call jumps, bounded inlining, all-int loop versioning, magic-multiply `%`/`//` | `u_cfg.zig` + `u_plan.zig` + `u_call_emit.zig` + `u_rt.zig` |
| `table-fallback-v1` (2C) | 64 B `TableHdr`, 9 B/entry split dense arrays, 18 B/slot AVX2 SwissTable + 6-slot inline micro-tables, loop/helper reset-in-place scratch, monotonic `TableArena` + unique-owner drop | `u_layout.zig` + `u_table_emit.zig` + `u_rt.zig` |
| `cross-call-loop-v1` (3) | Cross-call effect/alias hoisting, pinned buffer registers, dead-tag elision, strict non-FMA 4-wide AVX2 float reductions, selective `cmov`, branchless floor `%`/`//` | `u_proof.zig` + `u_plan.zig` + `u_avx2.zig` + `u_vec.zig` |

---

## Trial Gate Plan: `unified-pipeline-v1` (Rule Z-0)

### Gate 1 — Pure-Behavioral Compact Freestanding Blind Contract (`aot/blind/unified-pipeline-v1/`, H8)

A **pure-behavioral, compact freestanding C17 / GNU x86-64-v3** blind contract
(zero libc, zero mention of Mahina, Lua, AOT, JIT, compilers, or doc 94; **zero
prescribed implementation mechanisms** — never dictates "chunked slabs",
"guarded dispatch", or "4-wide AVX2" in `TASK.md` per `SKILL.md:60–71`),
registered cleanly in:

- `build.zig:339` (trial judge/oracle tool registration)
- `aot/blind/workloads.mah:765–790` (cohort workload registry)
- `aot/blind/sandbox.mah:403–421, 434–471` (freestanding-v3 build & section
  verifier)

Explicit contract budgets: **`<= 16 KiB` `.text`**, bounded `.rodata`/`.bss`
caps, SysV x86-64 ABI, exact input ranges, exact IEEE-754 bit-identity, zero
memory leaks across repeated sessions (`strace` + injected-`ENOMEM` cleanup),
and finite Zig bounds grammar over the core loops:

1. **Four Small Independently Scored Behavioral Seams:**
   - **Seam A (Wide Optional-Field Object Store):** allocate and update
     16-field records with optional/uninitialized fields whose handles remain
     valid across container growth (observable reference identity, exact
     absent-field sentinel behavior).
   - **Seam B (Callback Dispatch + Shared Mutable State + Sparse Key-Value Map):**
     indirect invocation across a small set of stateful operations sharing
     detached mutable state and mutating a mixed dense/sparse container with
     absent holes, deletions, and **exact VM-equivalent sparse border queries**
     (`src/table.zig:758–809, 1311–1335` — e.g., populated keys `2..80` yield
     border `80`, NOT contiguous prefix `0` — specified purely via observable
     operation histories and expected outputs).
   - **Seam C (Exact Strict IEEE-754 Reduction with Overlapping Input/Output):**
     strict non-reassociated, non-FMA floating-point accumulation and stencil
     update over caller-supplied slices that may alias at arbitrary offsets
     (observable exact bit result, fault-free boundary behavior).
   - **Seam D (Exact Numeric Edge & General Exponentiation Kernel — Rule Z-0 `pow` coverage):**
     exact IEEE-754 `pow(x, y)` (fractional, negative, zero, infinite, NaN
     exponents matching pinned `std.math.pow` bit-for-bit) plus signed 64-bit
     shift/floor/descending-loop boundary edges — ensuring general `pow` and
     fixed numeric lowering enter the compiler through a real trial rather than
     an untrialed bug fix!
2. **One Composed Whole-Process Seam:** combines Seams A + B + C + D in a
   single compact driver under repeated churn rounds, verifying flat RSS,
   minimal syscalls, injected-`ENOMEM` recovery, and bounded recursion depth
   handling.

### Gates 2–4 — Blind Rounds, Synthesis, Controlled Swaps & Finite Zig Bounds

- Gate 2 (R1) + Gate 3 (private R2) across authorized roster (`claude`,
  `codex`, `agy` — Antigravity Neon), strict request cap, manual source review,
  isolated scoring on CPU 3.
- Gate 4 separate Claude synthesis, controlled one-mechanism runtime swaps
  (non-moving chunked slab vs relocating growth, presence-bit vs tagged sparse
  rows, directional alias guard overhead, exact `pow` fast-int vs general path,
  dead-runtime elimination binary size; honestly acknowledging and measuring
  any edge-reconciliation spills introduced by `CheckedAsm` rather than
  claiming zero cost!), and finite Zig bounds search over the core loops.
- Hard stop for steering Gate 4 audit before writing compiler code.

### Gates 5–6 — Strict 4-Stage Non-Circular Workflow & Canonical Pre-Seal Gate (H10)

Every cohort (starting with `unified-pipeline-v1`, codified permanently in
`.claude/skills/aot-native-trial/SKILL.md` §5B) executes these **4 strictly
ordered stages**, keeping **Gate 5 Safe/Fast parity + leak checks** strictly
distinct from **genuine Gate 6** (`SKILL.md:225–245`):

1. **Stage 1 — Pre-Freeze Gate (MUST pass BEFORE freezing `gate5-candidate/`):**
   - **External AST & unit gates:** `aot/check/arch_gate.zig` (positive +
     negative fixtures), `just aot-test` (incl. 75/75 audited repros, fixed-seed
     fuzzer, `u_test.zig`), `zig build test`, `zig fmt --check aot/whole`,
     `just fmt-check`, `aot/cost/test_source.mah`, 9/9 open examples.
   - **Gate 5 determinism & leak checks:** ReleaseSafe and ReleaseFast
     candidate binaries emit bit-identical ELFs across all fixtures with `0`
     leaks (`std.testing.allocator` / `TrackingAllocator`).
   - **Differential Fuzzer Gate:** `>= 10,000` **distinct, admitted & executed**
     programs across Stage 1 shapes with per-family minimums and reachability
     witnesses (`tier-0 VM == AOT(--no-opt) == AOT(full-opt)`), `0` crashes,
     `0` compiler panics, `0` mismatches, `0` timeouts/truncations.
   - **Genuine Gate 6 (`SKILL.md:225–245` — distinct from Gate 5 parity!):**
     1. Profile cold AOT compilation from source to ELF (`compile_ns` stage
        breakdown), optimize dominant compile-time work, and verify identical
        output modulo relocation.
     2. Record measured AOT work/stage budgets.
     3. Document concrete determinism/replay-safe JIT transfer candidates in
        `aot/trials/records/unified-pipeline-v1/rule.md`.
   - **Independent LLM "WTF?!" Architectural & Process Sanity Audit (BLOCKING):**
     An independent LLM (different provider/model family from the implementer,
     fresh context) inspects the full diff, file layout, compiler structure,
     AST gates, and trial process. Any Critical/High boneheaded architectural,
     structural, or process defect blocks freeze; findings are resolved under
     **Rule Z-9** bounded rounds (max 3 rounds, settled by concrete evidence —
     no unlimited veto loops).
2. **Stage 2 — Immutable Candidate Freeze (`gate5-candidate/`):**
   - Build and freeze ReleaseSafe `aot-compile`, ReleaseFast `aot-compile-peer`,
     `candidate.tsv`, and `SHA256SUMS`, binding the Stage 1 fuzz report, Gate 6
     report, and "WTF?!" audit digest to the frozen `candidate.tsv` SHA-256.
3. **Stage 3 — Independent Unseen Private Scoring (`@stormy-wolf`):**
   - **New unseen cohort holdout:** `--preset unified-pipeline-v1` (`0`
     refusals, `0` mismatches, `0` `JIT PROCESS FAILURE`s, `0` `tier0`/`jit`
     regressions).
   - **O(1) 3-cohort previously sealed regression checks** (explicitly labeled
     **regression checks**, not fresh unseen holdouts; honestly acknowledging
     that this O(1) sample bounds regression-check cost rather than exhaustively
     re-timing all `N` historical holdouts, while all earlier cohorts'
     correctness checks remain covered locally in `just aot-test`): select
     `i_k = floor(k * N / 3)` for `k = 1, 2, 3` when `N > 3` (or all `N` when
     `N <= 3`) over **chronological first-seal commit order**, tie-breaking
     same-commit cohorts alphabetically (`#3 cli-number-v1`, `#6 dense-loop-v1`,
     `#10 cross-call-loop-v1` at `N = 10`). Record **BOTH**:
     - `vs --jit-native` (`0` correctness failures and `0` `JIT PROCESS FAILURE`s,
       where `JIT PROCESS FAILURE` = `warm_ns` or `cold_ns` strictly slower than
       `--jit-native` per `aot/trials/score.mah:83–95`), AND
     - `vs previous sealed binary` per metric (`warm_ns`, `cold_ns`,
       `peak_bytes`, `image_bytes`, `syscall_count`, `compile_ns`), reporting
       every regression openly in `rule.md` / `seal.tsv`.
4. **Stage 4 — Canonical Fail-Closed Pre-Seal Gate (`just aot-preseal-check <cohort>`) & Atomic Seal:**
   - Wired directly into the canonical `justfile` release/trial validation
     path (NOT an optional manual script!), alongside frozen
     `aot/trials/record.mah`. `just aot-preseal-check <cohort>` fails closed
     unless every Stage 1–3 artifact (AST gate, `>= 10,000` distinct admitted/
     executed fuzz report, genuine Gate 6 compile-time profile & JIT transfer
     notes, resolved "WTF?!" audit record, attested `private.tsv` /
     `private.sha256`, and 3-cohort `vs-jit` + `vs-previous` regression
     receipts) is present and cryptographically bound to the exact frozen
     `candidate.tsv` and live ReleaseSafe binary SHA-256, and **fails closed
     whenever any receipt reports a failed check or `JIT PROCESS FAILURE`**,
     before committing `seal.tsv` and `aot/trials/ledger.tsv`.

---

## Phasing

Incremental development slices — each slice is part of the final unified
architecture (never disposable scaffolding, Rule Z-7):

- **Phase 0 (Gate 1–4 trial):** Build pure-behavioral compact 16 KiB
  freestanding contract (Seams A–D incl. exact `pow` + composed driver), wire
  into `build.zig`/`workloads.mah`/`sandbox.mah`, audit, freeze, run blind
  R1/R2 + synthesis + runtime swaps + finite Zig bounds for
  `unified-pipeline-v1`.
- **Phase 1 (Frontend & Proof — `u_cfg.zig`, `u_proof.zig`):** Dynamic-reg CFG,
  per-activation/close-edge upvalue promotion, unified monotone lattice with
  doc 93 budgets, uniform `propagateStore`, full hoisted-base invalidation
  (inline stores/rehash/grow + may-grow calls), interprocedural init-before-read,
  and static lifetime solver (accepting bounded region cycles, refusing
  unbounded cyclic churn).
- **Phase 2 (Layout & Verified Plan — `u_layout.zig`, `u_plan.zig`):** Unified
  storage selector + single typed lowering plan with post-rewrite `verify()`
  and `--no-opt` toggle.
- **Phase 3 (Opaque `CheckedAsm`, Modular Emitters, Runtime, Faults & External
  AST Gate):** `u_cache.zig` (`opaque {}`, flushing closed leaf adapters,
  `EFLAGS` + `jcc` taken/fallthrough edge reconciliation, `syscall` clobber
  mask), `u_avx2.zig` (stratum 5), Stratum 6 data-owned emitters (`u_ops`,
  `u_table_emit`, `u_call_emit`, `u_ctrl_emit`, `u_vec`, `u_rt`, `u_fault`),
  `u_emit.zig`, `u_compile.zig`, `u_test.zig`, and `aot/check/arch_gate.zig`
  (positive + negative fixtures).
- **Phase 4 (Staged Shared Fuzzer — Stage 1):** Shared Mahina/Zig fuzzer
  runner + oracle + `--no-opt` in `aot_whole.zig` + AOT-compatible profile
  flags on migrated shapes from `tools/fuzz_jit.py` + 3 AOT bug-family shapes
  (`>= 10,000` distinct admitted/executed seeds with reachability witnesses).
- **Phase 5 (Cutover, Consumer Migration, Retirement, Genuine Gate 6 &
  Canonical Pre-Seal Seal):** Switch `compile.zig` to `u_compile.compile`,
  migrate all 6 consumers, keep inert `addTextLeaves` stub + all 6 fixed
  `inventory.zig:184` paths, delete 116 superseded/legacy files, run Stages
  1–4 including genuine Gate 6 and canonical `just aot-preseal-check
  unified-pipeline-v1`, and atomically seal with **0 untrialed
  language-lowering / IR operations**.

---

## Decisions

- **D0 — Single unified pipeline over patching 5 compilers (Bart, 2026-12-30):**
  Eliminate the multi-arm `if`-chain in `aot/whole/compile.zig` and build ONE
  unified whole-program compiler sealed through `unified-pipeline-v1` (Rule Z-7
  + Rule Z-0).
- **D1 — Option A: Zero legacy fallback & 0 untrialed language-lowering / IR
  operations (Bart, 2026-12-30):** Delete all 50 legacy compiler/leaf files and
  all 66 superseded Phase 1–3 files; keep inert `fn addTextLeaves` stub in
  `build.zig` and all 6 hard-opened fixed paths in `inventory.zig:184`; cleanly
  refuse the 5 untrialed features (`io.write`, `string.format`,
  `pairs`/`ipairs`/`next`, `...`, `<close>`/`__close`) at `op + line`, moving
  their tests to `aot/whole/test_deferred_untrialed.mah`; transparently list
  carried untouched host infra (`elf.publish`, `src/x64.zig`, `aot/machine*.zig`,
  `aot_whole.zig`, `leaf.ld`).
- **D2 — Flat `aot/whole/u_*.zig` 9-stratum DAG + external
  `aot/check/arch_gate.zig` (forced by frozen `inventory.zig`):** Unified
  compiler files stay flat in `aot/whole/`; `u_cache` is strictly earlier than
  `u_avx2`; the AST gate lives outside `aot/whole/` at
  `aot/check/arch_gate.zig` with positive and negative fixtures.
- **D3 — Retain 9 audited Phase 1 leaf libraries verbatim + trim
  `cli_startup.zig`:** Zero-bug leaf files stay intact on-demand via flushing
  closed `u_cache.zig` adapters and dead-runtime elimination.
- **D4 — Chunked non-moving slabs for pointer-bearing records/closures;
  `mremap` restricted to scalar dense arrays with full hoisted-base
  invalidation; bounded region cycles accepted under static lifetimes:**
  Eliminates `C24`/UAF structurally, preserves `dense-alloc-v1` THP wins, and
  satisfies `test.mah:289–309` without a tracing GC.
- **D5 — Mechanical enforcement over prose rules (Bart, 2026-12-30):**
  True Zig `opaque {}` `CheckedAsm` encapsulation (zero accessible `.raw`),
  flushing closed leaf adapters, `EFLAGS` + `jcc` taken/fallthrough edge
  reconciliation, `syscall` clobber mask, and external `aot/check/arch_gate.zig`.
- **D6 — Staged migration of `tools/fuzz_jit.py` (11 shapes) to shared
  Mahina/Zig JIT+AOT fuzzer with AOT profile flags (Bart, 2026-12-30; Rule #1):**
  Stage 1 before Gate 5A (`>= 10,000` distinct admitted/executed seeds with
  per-family minimums and reachability witnesses); Stage 2 post-seal verifies
  `--variants`/keyframes/seed-replay parity and retires Python.
- **D7 — Strict 4-stage Pre-Freeze -> Freeze -> Private Scoring -> Canonical
  `just aot-preseal-check` workflow with distinct Gate 5 vs Gate 6 (Bart,
  2026-12-30):** Hostile LLM "WTF?!" audit (Rule Z-9 bounded) and genuine Gate
  6 run pre-freeze; private scoring runs new unseen preset + O(1) 3-cohort
  chronological regression checks (`i_k = floor(k * N / 3)`, alphabetical
  tie-break: `#3 cli-number-v1`, `#6 dense-loop-v1`, `#10 cross-call-loop-v1`
  at `N = 10`, reporting BOTH `vs --jit-native` and `vs previous sealed binary`);
  canonical `just aot-preseal-check <cohort>` fails closed on any missing or
  mismatched digest before seal.

---

## Questions only building can answer

- **Unified `compile_ns` across small and medium scripts:** Whether running one
  unified proof pass over all scripts matches or improves `compile_ns` relative
  to Phase 3 (watch trivial 3-line CLI scripts to keep `u_cfg`/`u_proof`
  allocation-light). Settled by Gate 6 cold compile-time profiling and Gate 5A
  public/private `compile_ns` comparison.
- **Exact ELF sizes and speedups on the 6 newly-covered open examples:**
  (`dirty`, `frames`, `seating`, `interest`, `oscillator`, `random`) moving off
  145 KiB legacy `emit.zig` onto the unified pipeline. Settled by Gate 5A CPU-3
  measurement on all 9 examples.
- **Measured overhead of `CheckedAsm` edge-reconciliation spills:** Quantify
  whether any hot loop incurs measurable extra spills from strict edge
  reconciliation vs prior hand-tracked caches, and tune loop-header pinned
  register layouts if needed. Settled by Gate 4 swaps and Gate 5A profiling.

---

## Review

- **Round 1 (`@polar-tapir`, `Codex · Sol`, 2026-12-30):** Returned **BLOCK**
  with 3 Critical (`C1–C3`) and 7 High (`H4–H10`) concrete findings. All 10
  applied.
- **Round 2 (`@polar-tapir`, `Codex · Sol`, 2026-12-30):** Confirmed **`C1`,
  `C2`, `H6` RESOLVED**; flagged 1 remaining Critical (`C3`: true `opaque {}`
  `CheckedAsm`, `EFLAGS`/`jcc` edge bridging, `syscall` clobber mask, flushing
  leaf adapters) and 6 remaining High (`H4`: `inventory.zig:181/184`, carried
  host infra enumeration, explicit seal inputs; `H5`: `u_cache` strictly before
  `u_avx2`, complete `compile.zig` allowlist, `elf.zig:9` + test-only
  separation, positive DAG fixtures; `H7`: mixed `i64`/`f64` `for` limit +
  `@addWithOverflow`, capacity-checked `all_results`, inline-store hoisted-base
  invalidation + bounded region cycles, VM-equivalent logical `#t`; `H8`:
  pure-behavioral Gate 1 contract + `build.zig`/`workloads.mah`/`sandbox.mah`
  wiring + `pow` seam + drop 0-spill claim; `H9`: AOT profile flags avoiding
  `pcall`/`coroutine` + distinct reachability witnesses + `--variants`/keyframes
  parity; `H10`: canonical `just aot-preseal-check`, `vs-jit` + `vs-previous`
  on 3 regression presets, distinct Gate 5 vs genuine Gate 6). **All 7 applied
  above.**
- **Round 3 (`@polar-tapir`, `Codex · Sol`, 2026-12-30 — final round under Rule Z-9):**
  Confirmed `H4`, `H5`, `H7`, `H9`, `H10` RESOLVED; closed the 2 surgical
  residuals (`C3` complete outgoing physical state on `jcc` + clean-but-different-
  location diamond/backedge test fixture; `H8` VM-equivalent sparse border query
  per `src/table.zig:1311–1335`) and 4 checklist notes (`../machine_x64.zig` ban,
  orchestrator label passing for same-stratum runtime calls, `Aliases:1428–1429`
  citation + frozen Stage 1 quotas/witnesses, honest O(1) preservation goal
  phrasing + fail-closed receipt-failure check in `just aot-preseal-check`).
  Design review complete; proceeding to Slice 0 (`unified-pipeline-v1` Gate 1).

---

## References

- [93 — Whole-program inference before representation selection](93-whole-program-inference.md) (Bart's 2026-12-29 lifetime-only memory & explicitness policy, doc 93:109–146 solver budgets)
- `/home/bart/Projects/aot-sealed-audit/REPORT.md` (read-only audit of all 10 sealed cohorts at HEAD `795b5d18`, 78 findings, 75 verified `.mah` repros)
- [aot/whole/compile.zig](../../aot/whole/compile.zig), [aot/whole/elf.zig](../../aot/whole/elf.zig), [aot.zig](../../aot.zig), [aot_whole.zig](../../aot_whole.zig), [build.zig](../../build.zig)
- [.claude/skills/aot-native-trial/SKILL.md](../../.claude/skills/aot-native-trial/SKILL.md) (4-stage §5B pre-freeze/freeze/scoring/canonical pre-seal gates + genuine Gate 6)
- [tools/fuzz_jit.py](../../tools/fuzz_jit.py) (11 registered shapes at `:3725–3742`, `--variants`/keyframes at `:3998–4025`)
- [src/arith.zig](../../src/arith.zig), [src/fmath.zig](../../src/fmath.zig), [src/stdlib/math.zig](../../src/stdlib/math.zig), [src/table.zig](../../src/table.zig), [src/interp.zig](../../src/interp.zig), [src/repl.zig](../../src/repl.zig) (pinned tier-0 VM semantic ground truth)
- [aot/trials/ledger.mah](../../aot/trials/ledger.mah), [aot/trials/record.mah](../../aot/trials/record.mah), [aot/trials/history.mah](../../aot/trials/history.mah), [aot/trials/score.mah](../../aot/trials/score.mah), [aot/trials/inventory.zig](../../aot/trials/inventory.zig), [aot/trials/gate.mah](../../aot/trials/gate.mah), [aot/trials/images.tsv](../../aot/trials/images.tsv)
