# mahina — project instructions

mahina is a Lua-shaped (not Lua-compatible), dynamically-typed language with a
tracing JIT and a time-travel trace visualiser, written in Zig. Start with
`docs/design/00-architecture.md`; the companion docs (`01`–`04`) own the trace
lifecycle, determinism, GC/memory, and the snapshot/replay schema.

For AOT experiments, load the `aot-native-trial` skill
(`.claude/skills/aot-native-trial/SKILL.md`) before starting or resuming work.

## Rules

### Rule Z-0: Anything performance-sensitive goes through trials. No shortcuts.

Bart, 2026-12-28, verbatim:

> Claude. I have been very, fucking, goddamn, specific about this. Anything performance sensitive goes through trials. NO GODDAMN SHORTCUTS! I do not understand how to make you understand this any better than 28 fucking rules that tell you how to behave that you still seem to ignore more often than not.

What that means here:

- **No trial, no landing.** Code the AOT compiler emits, and anything else
  performance-sensitive in it, goes through the complete `aot-native-trial`
  process, every gate in order, **before** it is written into the compiler or
  called supported. A correct first version that passes parity is not done.
- **No agent grants an exception**, a steering session included. "It's
  trivial", "the best code is well known", "features first, trials later" and
  "it's only a bug fix" are the shortcuts this rule forbids. All of them were
  used on 2026-12-28.
- **Never order or accept work that skips it.** Whoever hands out the work
  checks for the trial record before accepting the result.
- **Don't ask Bart whether to run a trial.** It is already answered: yes, for
  every gap, provider rounds included, within the skill's request limits.
- **Trials score whole programs too**: memory, binary size, system calls and
  cold caches, next to warm speed. A warm loop alone chose 63 KB of lookup
  tables for printing an integer.
- **Say plainly what has not been through a trial** whenever reporting it.

### Rule #1: Zig for performance-sensitive work, Mahina for scripts. No new Python.

**Write performance-sensitive code in Zig from the start, including prototypes
and offline experiments.** Compilation time counts. Source analysis, IR,
legality checks, candidate generation, dependency graphs, scoring, selection,
register allocation, code emission and execution all belong in Zig.

Write harnesses, orchestration, measurement collection, offline calibration,
independent verification and reporting in Mahina. Migrate existing Python
scripts as you touch them. If Mahina lacks a capability, improve Mahina rather
than adding Python. Move performance-sensitive harness work to Zig before
extending it. The compiler and runtime must work without Python.

### Rule Z-1: Verify the Zig stdlib before relying on it — do not trust memory.

We pin an exact Zig toolchain (`.zig-version`, currently the 0.17.0 release).
Zig is pre-1.0: between pins the stdlib is a moving target and
your training data about it is stale — function names, signatures, the whole
`std.Io` writer/reader model, build-system APIs, and `std.fmt` have all churned
and will keep churning. **Before you call or depend on any stdlib API, confirm
what it actually is in the pinned toolchain.** Read the source under
`$(dirname $(readlink -f $(which zig)))/lib/std/` (or wherever `.zig-version`
resolves to) and check the real signature, fields, and behaviour. `zig init` is
the source of truth for current `build.zig`/`build.zig.zon` shape.

Concretely:
- Grep/read the actual `lib/std/**.zig` for the symbol; don't guess the name or
  arguments. (`std.Io.File.stdout()`, `File.Writer` via `@fieldParentPtr`, the
  `Io.Threaded` instance, `Writer.fixed`, etc. are all things memory gets wrong.)
- If a build fails with "no member named X" or a signature mismatch, the fix is
  to read the current source, not to try variations.
- Things already verified the hard way (see `00-architecture.md`): guaranteed
  tail calls are **LLVM-backend only** (`use_llvm = true`); `refAllDeclsRecursive`
  is gone; `**`/array-repeat wants symmetric whitespace; the stdout writer needs
  an `Io` instance and a stably-addressed `File.Writer`; `std.lang.Optimize`'s
  fields are `.debug`/`.safe`/`.fast`/`.small` (the `.ReleaseFast`-style names
  are deprecated decls that `==` can't compare against; the `-Doptimize=`
  strings are unchanged).
- `std.debug.assert(expr)` still evaluates `expr` in ReleaseFast. LLVM
  drops it only when it can prove the call pure; a hash lookup or a scan
  loop behind it runs on every pass. An unguarded
  `assert(... countCodepoints(content))` rescanned every new string in
  release (str_concat_grow 13.8%, io_read_all 22.6%). A Safe-build
  witness that calls more than a field read is written
  `if (std.debug.runtime_safety) std.debug.assert(...)`.
- std's stack unwinder must never see a JIT PC (`src/jit_unwind.zig`: since
  0.17.0 each one costs a full `.eh_frame` re-parse, and `SafeAllocator`
  traces every allocation in Debug). Every root we own installs
  `pub const debug = mahina.jit_unwind.debug;` (`main.zig`, `capi.zig`), and
  test binaries get it from `tests/test_runner.zig` via `MahinaTestRunner` in
  `build.zig`. A new executable or test root that can run native code must
  do the same; executable memory must be mapped through `nativegen_mcode.zig`
  so it is registered.

### Rule Z-2: Confine the churning frontier to wrappers.

Per architecture principle #4 we stay on Zig's bedrock (manual memory, comptime,
tail calls, inline asm, C ABI) and avoid the churn (async/`std.Io`, bleeding-edge
stdlib). Where we genuinely need a churny surface, confine it to one wrapper so a
toolchain bump is a one-file fix, not a sweep. Example: all `std.Io` writer use
and `Value` text rendering live in `src/io.zig`; the VM core and `Value` stay
free of it.

### Rule Z-3: Keep it green and tested.

Every phase lands behind `zig build test`. Pure logic (numeric semantics, the
value model, lexer/parser rules) gets its shape pinned with tests. Don't proclaim
success while anything is red (global Rule #3).

### Rule Z-4: Inject allocators; account at the boundary.

Allocation is the runtime's main enemy. Every subsystem takes an
`std.mem.Allocator` parameter — never reach for a global heap (the only
deliberate exception is the diagnostic stdout path in `src/io.zig`, which is not
VM data). Tests run on `std.testing.allocator`, which leak-checks; a `defer
…deinit()` for every owning structure is mandatory, not optional. For runtime /
embedding memory introspection, wrap the backing allocator once in
`mem.TrackingAllocator` (live/peak/total bytes, outstanding-allocation count,
`assertNoLeaks()`) and feed every subsystem from it. Prefer arenas for
parse-once/free-all lifetimes (the AST already does this).

### Rule Z-5: Keep the stdlib inventory in lockstep with the stdlib.

`docs/lua-stdlib-inventory.csv` is the canonical map of the Lua 5.4 standard
library we draw from: one row per function/constant, columns
`category,function,tier,status,description`. `tier` is the disposition
(`core` = pure deterministic language; `base-host` = host effects installed in
every VM; `cli-binding` = the OS world the default CLI ships and a game host
omits; `excluded` = won't implement, determinism-hostile or out of scope), and
`status` is implementation progress (`implemented`/`partial`/`not-started`, or
`n/a` for excluded rows). Whenever you add, finish, rename, namespace, or drop a
stdlib function, update its row in the **same change** — flip `status`, move the
`tier`, or add the row — so the inventory never drifts from the tree (global
Rule #3 spirit). It's the at-a-glance "what's left to replicate" for mahina.

### Rule Z-6: We are building a LANGUAGE, not a benchmark-optimiser. NEVER optimise for a single benchmark!!!

**We do NOT optimise for benchmarks — we optimise for general language speed. The
benchmarks are a MEANS TO AN END, never the end itself!!!** When you have a choice
between something that helps a single test case / benchmark and something that
helps all of them (or is otherwise more general), you pick the general thing —
**ALWAYS**, even when the narrow fix looks cheaper or lands sooner. A change that
speeds up `nsieve` (or any one benchmark) but does nothing for programs in general
is the WRONG change; a change that makes the language faster across the board and
*also* happens to help `nsieve` is the RIGHT one. If a design ever starts bending
toward "what does this specific benchmark need," STOP — that's the smell of
building an "nsieve-optimised language" instead of a fast language. A benchmark is
just an instrument that tells us where general speed is missing; fix the general
gap it reveals, not the instrument's reading. When in doubt, prefer the more
general mechanism that still helps the benchmark at hand.

**A speed claim needs results on real scripts and other programs the author
didn't write or see, for both compile time and run time. An optimization that
helps only one program or its variations is removed.**

### Rule Z-7: If the foundation is wrong, fix the foundation now — do not spend a week polishing around a known structural change.

Incremental work is valuable only when the current architecture is sound and the
increments move directly toward the intended design. Once profiling, code reading,
or an accepted design establishes that the broader structure is built on sand,
**stop splitting hairs inside that structure and make the larger architectural
change immediately.** Do not stack increasingly elaborate caches, predicates,
special cases, or temporary optimisations onto machinery we already know must be
replaced. Do not defer the structural fix merely because a narrower patch is easier
to land or measure.

Concretely:
- Before starting another local optimisation, ask whether it survives the known
  end-state architecture. If not, do not build it.
- Treat repeated failure of local fixes as evidence to move up a level, not as an
  invitation to invent one more local fix.
- Prefer a few days replacing an unsound boundary, ownership model, data layout, or
  subsystem split over a week tuning symptoms around it.
- When a larger change is already known to be necessary, design and implement that
  change now, with tests and measurements at its real boundaries. Incremental
  landing may still be used to keep the tree green, but the increments must be
  slices of the final architecture — never disposable scaffolding or detours.
- Performance work still starts with profiling (below), but once the profile points
  to a structural bottleneck, fix the structure rather than repeatedly shaving its
  call sites.

The threshold is knowledge, not discomfort: do not invoke “architecture” to skip
ordinary focused work, but do not demand another round of proof after the structural
cause and required direction are already established.

### Rule Z-8: Exit patching already exists — diagnose a hot native seam layer by layer before building ANYTHING.

Native→native exit-branch patching (LuaJIT's `lj_asm_patchexit`, adapted for
mahina's coarse-deopt model) is BUILT and always on. Do not re-diagnose a hot
runtime seam as "we need exit patching" and do not build new mediation layers
(ledger row kinds, burst tweaks, selection heuristics) around one. The moving
parts, so you don't have to rediscover them:

- **Slot machinery**: every compiled trace has a per-exit jump-slot array
  (`CompiledTrace.slots`); `commitSlotMutation` (`trace_native_registry.zig`)
  writes a target address into a slot — either `shared_exit` (back to the
  runtime) or a child trace's native entry. Arming/disarming lives in
  `trace_link.zig` (`armNativeLink` / `arm`, the single funnel).
- **Arm kinds** (`ArmKind`, `trace_native_registry.zig`): `link_terminal`,
  `ordinary_guard`, `loop_done_linked`, `region_bridge`, **`sibling_handoff`**
  (Part S, doc 17 — a failing ordinary deopt exit patched to jump into a
  SAME-anchor sibling's entry, re-running the iteration natively; this is the
  coarse-deopt equivalent of a LuaJIT side trace), `ret_cont`, `call_head`.
  Arms come from TWO paths: the receipt watch (`noteSiblingTerminal` →
  `siblingHandoffEligible`, branch-guards-only) AND the provenance drain
  (`trace_regionops.zig` ~line 711, which admits e.g. `guard_append` exits).
- **Silent promotion** (doc 17 B-3/B-4): armed cycles only stop paying
  per-row ledger costs once promoted to a silent set, which requires their
  region to be `armable` — i.e. owner election in
  `trace_region_topology_build.zig` (~line 377) succeeded. A fully-closed
  SCC (dispatcher-entered cycle, e.g. inner loop + its post-loop
  continuation) can fail election and mint `armable=false` forever — that
  is doc 47 Increment B.

**The diagnosis ladder** — when profiling shows per-row seam costs between
traces (deopt/handoff rows, bursts ending at `LEDGER_CAP`, "silent:
candidates=0"), check in this order with `-Djit-debug` probes; each layer can
look like the one below it:
1. **Is the exit armed at all?** `sibling-arm:`/`bridge-arm:` probe lines; a
   ledger deopt row with `outcome=yielded` PROVES the slot is armed (yielded
   is only stamped when an armed jump was suppressed by the ledger cap —
   `nativegen_emit.zig` ~line 724). Armed ⇒ the seam is NOT a missing arm.
2. **Armed but rows still written every burst?** Then the blocker is silent
   promotion: check `region: mint ... armable=...` and the `silent
   rejects:`/`silent:` summary. `armable=false` on a closed SCC = owner
   election (Increment B territory), not arming, not eligibility.
3. **Not armed?** Only now look at eligibility (`siblingHandoffEligible`,
   `exitIsPreEffect`, per-kind checks in `arm`) and the evidence path
   (`noteDispatcherLedgerTerminal` charges only terminal deopts with
   outcome `.normal`). Widen a gate only with an explicit soundness +
   progress argument (the branch-only gate is a scar from a measured nsieve
   ping-pong, +128%).

Only if no arm kind can ever express the transition is new machinery on the
table — and then it goes through a design doc first. Read doc 47
(`docs/design/47-f64-array-append.md`) before touching any of this: it holds
the fill-then-reuse staleness story, the convergence path, and the
outstanding increments.

### Rule Z-9: Bound review rounds. Never wait for unanimous approval.

Reviewers identify risks; they do not vote on whether work may proceed.
This rule supersedes any “repeat until both approve” instruction in a design
or handoff, including `CURRENT_TASK.md`.

- **Before implementation:** stop as soon as no Critical or High findings
  remain, even after the first pass. Otherwise aim for two rounds, with a
  third only for outstanding Critical or High findings. **Three is the hard
  cap.** One pass over a revision counts as one round regardless of reviewer
  count. Confirmations count too; a new commit, reviewer or session does not
  reset the count for the same design.
- **Then implement.** Turn remaining risks into concrete checks and tests.
  Medium and Low findings never trigger another round. If a genuine blocker
  prevents safe implementation and needs Bart's decision, bring him the
  specific issue instead of requesting another review.
- **After implementation:** run one review of the working change. Fix and
  verify findings against the code and tests; do not start a confirmation
  loop. Resolve disagreements with evidence, not another vote. The review
  cap does not waive correctness, determinism or performance gates.

## Editors

**There is never a VS Code extension.** Editor integration targets Zed
(`editors/zed`) and the Tree-sitter grammar (`editors/tree-sitter-mahina`); the
LSP and DAP servers stay editor-neutral, but do not propose, plan, or ask about a
VS Code extension (decided by Bart, 2026-11-11).

## Build

Use the `just` recipes (`justfile`) as the canonical entry points — they wrap
the `zig build` invocations and, for benchmarks, guarantee the right binary.

- `just build` — build the CLI. (`zig build`)
- `just fmt` / `just fmt-check` — format the repo's `.lua`/`.mah` sources in
  place / check that they are formatted (`mahina fmt`, doc 83). `just test`
  runs the check, so write mahina code through the formatter.
- `just test` — run all unit tests, the gate. Depends on `build`, so it also
  refreshes `zig-out/bin/mahina` (Debug) — no more debugging a stale CLI after a
  test-only run. (`zig build && zig build test`)
- `just run -- <script> [args]` — run the CLI. (`zig build run`)
- `just release` — build the optimized CLI (`zig build -Doptimize=ReleaseFast`).
- `just bench [args]` — run the benchmark suite (`bench/run.py`); **always
  rebuilds ReleaseFast first**, so you never benchmark a stale Debug binary.
  Args pass through (`just bench --filter str`, `just bench --reps 7`). See
  `bench/README.md`. ALWAYS benchmark via this recipe, never a bare
  `python3 bench/run.py` against whatever happens to be in `zig-out/`.
- `just check-version` — hard-fail on toolchain drift (CI). NB: this rebuilds
  `zig-out/bin/mahina` as **Debug**; re-run `just release`/`just bench` before
  timing anything afterward (a plain `zig build`, `zig build test`, or this
  recipe leaves a Debug binary that benchmarks ~20× slow).
- `just shadow <dest>` — make an A/B shadow copy of the tree for baseline
  binaries. **Never build in a bare `cp -r` copy: the copied `.zig-cache` can
  hand you a binary built from THIS tree's sources as your "baseline"** (it
  did — the phantom "+2% fft" of CURRENT_TASK LATEST-69). The recipe strips
  `.zig-cache`/`zig-out` so that can't happen; after restoring the baseline
  sources in the copy (`git show HEAD:<file> > <file>`) and building, verify
  with `nm <bin> | grep <new-symbol>` (must be empty) before trusting any A/B.
  **Put shadow trees under `/home/bart/Projects/` (e.g. `~/Projects/lune-shadow-<name>`),
  never `/tmp`:** `/tmp` is memory-backed, so a build that fills it takes the
  machine down, whereas `~/Projects` is its own disk and only fails with
  ENOSPC. Delete a shadow when its A/B is done; they run to GBs each.
- `just cli [out]` / `just cli-smoke [out] [platforms]` — the release CLIs
  (`tools/mahina-cli.sh`: six platforms, stripped ReleaseFast, the `viz/` UI
  embedded via `-Dviz-dist` for `mahina viz`) and their smoke test, which
  also runs `install.sh` (the Linux/macOS `curl | sh` installer) against
  them via `tools/install-smoke.sh`. Needs Node >= 22.13 + pnpm (the
  version `viz/package.json` pins; `viz/pnpm-lock.yaml` is the only lockfile —
  never `bun install` there; `pnpm test` runs Vitest).
  `mahina viz`'s server, `src/viz_server.zig`, is the CLI's only `std.Io.net`/
  `std.http` user (Rule Z-2) and stays out of the VM core.

**Live JIT debugging — never hand-add `std.debug.print` scaffolding.** The
permanent facility is `src/jitdbg.zig`: build with `zig build -Djit-debug=true`
(tests: `zig build test -Djit-debug=true`), then enable at runtime with the CLI
`--jit-debug` flag or `vm.trace.config.debug_log = true` in a test (per-VM, so
parallel VMs stay quiet). You get dispatcher receipts and link arm/disarm/
retire events on stderr, plus on-demand `trace.dbgDumpGuardFailures()` /
`trace.dbgDumpCache()`. In a normal build every call site is comptime-false and
compiles to nothing, so `self.trace.dbg(...)` call sites are free to leave in
permanently — when you need a new probe, add it as one of those, not as
throwaway scaffolding.

## LuaJIT is dedication, not magic — and not a talent ceiling

When mahina is N× slower than LuaJIT, that gap is **not** innate genius and it is
**not** a wall. Mike Pall isn't superhuman; he spent ~15 years relentlessly
optimizing one thing and hand-writing assembly. Any dedicated engineer could
build something like it given that commitment. Two consequences, and you must
hold both:

1. **"Is it possible" is always answered yes.** Never invoke "too hard," "out of
   scope," or "structural work we can't do" to wave away a benchmark gap. The
   technique is real, achievable, and — decisively — **we have the source**
   (`~/Projects/LuaJIT/src/`: `lj_record.c`, `lj_asm_*.h`, `lj_opt_*.c`,
   `lj_crecord.c`, …). Everything Pall did is sitting there to read. So if we
   *cannot* replicate a thing he did, that is a **shocking failure on our part**,
   not an acceptable "it's beyond us." Go read how he did it before concluding
   anything is out of reach.
2. **The gap is years of accumulated grinding — close it the same way.** One
   named technique at a time, measured and landed, never one heroic leap to
   parity. When you catch yourself treating a LuaJIT number as an unreachable
   ceiling, stop: name the specific technique, read how Pall did it, implement
   it, measure, repeat.

Anything we do **on top** of what Pall did is bonus, not the bar. Bart is
"cheating" by pointing the combined intelligence of three LLMs in parallel at
the same single-minded optimization problem Pall ground on solo — so matching
him is the floor we owe to the fact that we can read his source, and beating
him is the upside that parallelism buys. Replicate first; the gravy comes after.

**The one legitimate asterisk: determinism and full session replay.** mahina
carries weight LuaJIT doesn't — byte-identical 8-mode equivalence and
time-travel replay. So the *only* defensible reason a Pall technique can't be
lifted verbatim is that doing so would break determinism or replay (smuggling a
clock, RNG, or raw address into a tiering decision; making a trace
non-reproducible). Even then this is a constraint on **how**, never a licence to
skip the win: find the determinism-preserving equivalent of his mechanism — as
we already did with the direct-mapped hotcount and `int_of_float`, both pure
functions of deterministic counters — rather than declaring the technique
impossible. "Replay forbids it" only ever justifies *adapting* the mechanism.

## Performance: profile FIRST, then optimize the part that's actually hot

**Hard-won lesson (nsieve, June 2026): before optimizing the JIT, `perf record` the
benchmark and confirm where the time actually goes — do not assume the traced code is
the bottleneck.** We spent a whole arc making the *traced* loops faster (float
loop-limit → int specialization, then hoisting invariant array base pointers) and the
second change moved nsieve's wall-clock by 0.00s. A 60-second profile would have said
so up front. The JIT was ~3% of the runtime; we were polishing the 3%.

How to actually find the bottleneck (this is the recipe, reuse it):

```sh
zig build -Doptimize=ReleaseFast
NS=~/Projects/LuaJIT/bench/nsieve.lua
perf record -g -o /tmp/p.data -- ./zig-out/bin/mahina --trace --jit-native $NS 9 >/dev/null 2>&1
perf report -i /tmp/p.data --stdio --no-children | grep -vE '^\s*#' | head -25
```

Then **roll the symbols up by tier**, because per-symbol noise hides the real split.
The one number that matters first is *how much runs on native JIT code vs the tier-0
interpreter* — sum the `[JIT]` rows vs `interp.Vm.exec`:

```sh
perf report -i /tmp/p.data --stdio --no-children | grep -vE '^\s*#' | awk '
/\[JIT\]/ {jit+=$1} /Vm\.exec/ {exec+=$1} /Table\.(get|set)/ {tbl+=$1}
/hash|wyhash|getIndex/ {hsh+=$1}
END{printf "native [JIT]: %.1f%%\ntier-0 Vm.exec: %.1f%%\nTable.get/set: %.1f%%\nhashing: %.1f%%\n",jit,exec,tbl,hsh}'
```

**Standing rule (doc 31 D3, str_gmatch 2026-08): a bench that stays flat after a
coverage lever gets a `--jit-stats` run BEFORE any verdict.** `./zig-out/bin/mahina
--trace --jit-native --jit-stats <bench>` prints the native-vs-tier-0 split by
iterations AND TSC cycles, per-anchor. "fallback despite a trace" above a few %
is the first suspect — str_gmatch sat at 3.3% native residency on a *healthy
committed trace* for a whole arc because gating starved dispatch, and we
"measured" native≈tier-0 on that starved run. The board now carries a `res%`
column (from the same output) so a flat row at low residency is visible without
a profiling session; native-vs-tier-0 per-iter cycle claims are citable only
from `--jit-stats`, never from a perf profile alone.

Two gotchas that bit us, so read percentages carefully:
- **Percentages are relative to a shrinking denominator.** A *working* JIT makes
  `Table.get` look like a *bigger* fraction (19% with JIT vs 8.5% pure-tier-0) only
  because the JIT removed `Vm.exec` time from under it. Always cross-check against a
  pure tier-0 run (`./zig-out/bin/mahina $NS 9`, no `--trace`) before concluding a
  symbol "got worse."
- **Isolate a suspected loop instead of arguing about it.** Extract the loop into a
  standalone script with the same call shape and time it + `--dump-native` it.
  `--dump-native` saying "no traces recorded" / "unsupported" is the signal a hot loop
  never tiers up.

> **CORRECTION (2026-07-11).** The verdict below was substantially wrong and is kept
> only so the stale reasoning is visible. Two independent agent investigations (fable +
> gpt-5.6-sol) plus a clean A/B disproved it. What actually holds:
> - **The init loop `for i=2,m do p[i]=true end` traces and compiles to native** via
>   `guard_append → astore_append → loop` (~413 bytes x86-64); `--dump-aborts` shows
>   **zero** aborts. It is ~25–35% of the run, not ~40% "fully interpreted". The
>   "array growth aborts recording → no trace" claim predates the `astore_append` work
>   and is false.
> - nsieve is ~85–90% tier-0 by *cycles* (dispatch + arith helpers over the outer scan),
>   not "~96% because the init loop can't trace".
> - The "make side-trace linking native" lever (below) was built as doc 15 + doc 16, and
>   on nsieve it is **performance-neutral, not a win**: `driveChain` re-enters the runtime
>   per transition (~600ns), which cancels the benefit on 1–2-iteration prime clusters.
>   The real win needs LuaJIT-style exit-branch *patching* (guard patched to jump straight
>   into the side trace, no runtime re-entry). See `docs/design/16-coherent-state-chaining.md`
>   → "nsieve outcome (corrected)".

**nsieve verdict on file — STALE, see correction above:** ~96% of nsieve runs on the
tier-0 interpreter; the JIT covers only two non-branchy inner loops' steady state. The
remaining LuaJIT gap (~5×) is structural JIT-*coverage*, not codegen tightness — making
already-traced code faster cannot close it. The levers, in order:

1. **Untraceable array growth (~40%, biggest).** ~~The init loop `for i=2,m do p[i]=true
   end` grows the array, recording aborts, and it runs *fully interpreted* with no trace
   at all.~~ **FALSE — see correction above; the init loop traces via `astore_append`.**
2. **Side-trace linking already EXISTS but dead-ends on tier-1a.** `tryChainExit`
   (trace.zig, called from the dispatch loop in interp.zig) already does exit-PC
   chaining: on a side-exit it looks up a trace anchored at the exit PC and runs it —
   guard-failure counters + `--trace-hotguard` + side-trace recording are all built. The
   catch: the chain executes via `irinterp.execute` (**tier-1a only**, trace.zig:707),
   and tier-1a is ~equal-to-slower than tier-0 on these bodies (`--trace` 1.20s vs tier-0
   0.79s), so a *successful* chain swaps tier-0 for something no faster — the gate
   correctly retires it. To make linking pay, the chain must dispatch the side trace's
   **native** code (chain native→native), which the float-limit unlock finally makes
   possible (the inner bodies are now native-able and beat tier-0). Do NOT "add
   side-trace linking" — it's there; the work is making the chain path native.
3. **Faster tier-0 dispatch** (threaded/computed-goto) for the genuinely-interpreted
   remainder — untouched.

## Reporting results

Bart knows benchmark and codegen numbers move a little with every build and
every run (code layout, alignment, machine noise). Don't add that hedge to
result reports. State the numbers, and only call out noise when it changes the
conclusion (a difference as large as the spread, a load spike that makes a run
unusable).
