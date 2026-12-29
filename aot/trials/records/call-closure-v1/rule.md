# Call closure v1 — Phase 2B Gate 5A + Gate 6 Seal Record

Base `f3a33082` (`experiment/aot`, post-Phase 2A seal `df3caead` + Phase 2B Gate 4 `3bf9b1e7` + lifetime-only policy `f3a33082`).
- Freeze #1 (`8df90925048537c0f0ceaed420ece571afce21a3a2381abd126bca0fee5f1107`, archived & verified at `/home/bart/Projects/call-closure-v1-trial-runs/rejected-1/gate5-candidate/`) scored 40/50 on unseen private holdout (5 general gaps).
- Freeze #2 (`455ec74bd04907385576530d73209e155222d189368ea2c712e1153494346232`, archived & verified at `/home/bart/Projects/call-closure-v1-trial-runs/rejected-2/gate5-candidate/`) scored 47/50 on unseen private holdout (40/40 boundary/error checks PASS, 0 silent bugs; blocked by 1 refusal + 2 JIT losses).
- Freeze #3 (`ba19eb6b984dafda72dc36075283846ad65949b62a0aabaf32d622e6ed456c65`, archived & verified at `/home/bart/Projects/call-closure-v1-trial-runs/rejected-3/gate5-candidate/`) passed **50/50 correctness & compilation** on unseen private holdout (`0` refusals, `0` mismatches, `8/10` timed beating JIT by `1.77×–14.09×`), blocked by 2 timed JIT losses (`0.47×`, `0.65×`).
- Freeze #4 (`3c7d9c01c3e403e07adbe8d8b7bf0d08b383611d45a853d789a2191c7c1f00a2`, archived & verified at `/home/bart/Projects/call-closure-v1-trial-runs/rejected-4/gate5-candidate/`) held **50/50 correctness & compilation** (`0` refusals, `8/10` timed up to `16.5×` vs JIT), blocked only by `.tagged` (`int | float`) taint from `tonumber(arg[k]) or <int_lit>` leaking through both remaining hot loops (6×–10× unconditional out-of-line `mod`/`idiv` helper calls plus 70–119 tag-check branches and 180–273 boxed memory ops/iter).
- **Freeze #5** implements General Rule #1 (preheader `all-int` loop versioning with proto-scoped inlined slots and 3-state `{exact_int, int_or_nil, none}` lattice), General Rule #2 (inline `tag == int` fast path + constant-divisor exact ceiling-reciprocal magic-multiply for `.tagged` `%` and `//`), and strict Mahina integer-only bitwise semantics (`src/arith.zig`), and passed unseen private holdout scoring (**50/50 PASS**, **0 JIT losses**, **0 non-blocking private regressions**), sealed atomically in `seal.tsv` and `aot/trials/ledger.tsv`:
  - Primary Safe `aot-compile`: `6befd2747d35bf54633b640d7b4c86b8a8a00c3abe84c9fcd97a79ff6f5589e9`
  - Peer ReleaseFast `aot-compile-peer`: `eb3fba79c42471175f4af052aff0fe234302b1d2bfde6240983de696ecf35147`
  - `candidate.tsv`: `40649efadaf5f484dc915ad84a6040376cbb5984545eb1f81bc40a1c66d1be10`
  - Inventory delta vs `aot/trials/ledger.tsv`: **414 declarations** (`413` added under
    `aot/whole/call_closure*.zig`, `1` narrow dispatch hook `fn.compile.compile`; `0`
    removed; `2046` unchanged; all prior Phase 1 & Phase 2A seals untouched; all legacy
    `untrialed` rows untouched).
  - **Private unseen holdout (`private.tsv`):** **50/50 PASS** (`10/10` timed + `40/40`
    boundary/error checks, `0` refusals, `0` wrong outputs, `0` `JIT PROCESS FAILURE`s,
    `0` non-blocking regressions; warm **`1.10×–21.01×`**, cold **`1.10×–20.99×`** vs
    `--jit-native`, Peak RSS **`5.9×–34.6×`** smaller, syscalls **`3–13`** vs `47–726`).
    - `private.tsv` SHA-256: `66d13871f63a71e5a0cc1eb28f66161e503b590cf2250b30e068253db0550e5e`
    - `private.sha256` SHA-256: `f30cb976afdac709e6ed8aa8605e35591e39023db1e8289ba33fa0a6fcedb131`
    - External attestation commit (`../aot-open-corpus`): `692ee0b10e6f27d049682580025e328e8b28b83a`

## General Phase 2B compiler transfer rules (`bounds.md` §4, Rule Z-6)

Implemented in isolated modules under `aot/whole/call_closure*.zig` (`call_closure.zig`,
`call_closure_cfg.zig`, `call_closure_webs.zig`, `call_closure_proof.zig`,
`call_closure_emit.zig`, `call_closure_fault.zig`, `call_closure_ops.zig`,
`call_closure_test.zig`), wired via one narrow dispatch hook in `aot/whole/compile.zig`
(after `record_shape.compile`, before legacy lowering; requires `budget.closures > 0 or budget.has_dynamic_call` so non-closure programs return `null` immediately with zero allocation):

1. **Whole-program lifetime-based closure & capture-cell lowering (`call_closure_webs.zig`, `call_closure_proof.zig`, `call_closure_emit.zig` — 100% lifetime-based, zero GC):**
   - Pure / non-capturing local functions lower to direct static `call` with zero
     environment allocation.
   - Bounded non-escaping sibling-closure factories — whether returning multiple closures
     via multi-return `return f, g`, transitive nested factories `maker -> inner -> fn`,
     or closed-shape records `{ step = step, read = read }` / tuples (including
     `webIsOnlyGetField` specialization of returned-record factories with zero heap
     allocation and 3 total syscalls, plus literal 1-based dense tables of factory-produced
     closures `{ make(...), make(...) }` tracking per-entry static factory handles) —
     lower to stack/frame-promoted shared capture cells (`static_cell`, zero heap
     allocation, zero memory syscalls) or slab cells when escaping inside tables/loops,
     with verified sound closure identity (`verifyClosureIdentity`).
   - Exact Lua `close_upvalues` detachment at **every** lexical block exit (including
     nested and sibling `do ... end` blocks reusing the same bytecode register slot) as
     well as loop exits, `break`, and `return`: `call_closure_webs.zig` splits register
     webs across `close_upvalues`, assigning distinct isolated capture slots/fields per
     lexical web so sibling blocks never alias.
   - Loop-detached uniform closure arrays (`for i = 1, m do fns[i] = function(...) ... end`)
     and loop-created sibling-closure factories lower to **one contiguous flat unboxed
     AoS capture-cell slab** (`8 B` per unboxed `i64`/`f64`/`bool`/ref field; `0`
     per-closure heap objects; `0` pointer chases). Bounded **`<= 32 KiB` stack fast
     path** (`0` memory syscalls), else single anonymous `mmap` + `munmap` on all exits
     (including runtime errors) via the Phase 1/2A Linux OS-shim (`MADV_HUGEPAGE` +
     `MADV_POPULATE_WRITE` only at natural size `>= 2 MiB`).
   - Captured `nil` and optional `T | nil` upvalues in closure factories preserve exact
     `nil`/optional tags across factory parameters and capture cells, emitting exact
     VM arithmetic/index/comparison nil-error diagnostics (with prior stdout flush +
     nested `stack traceback:`).

2. **Guarded small-set closure dispatch (`call_closure_proof.zig`, `call_closure_emit.zig`):**
   - Call sites with a statically bounded candidate closure set (`<= 8` entries,
     including dynamically-indexed tables of factory-produced closures `{ make(...), ... }`,
     tables mixing closures with `nil` and non-callable scalars, or pure `nil`/scalar
     tables) emit a direct tag-switch (`cmp/je`) to direct specialized targets (and inline
     eligible targets), with `.closure_dyn` storing compact 0-based slab indices or static
     factory cell handles (immune to `mremap` pointer invalidation). Larger indirect
     dispatch tables (`> 8` targets) refuse cleanly (`error.Outside`) to avoid linear
     code-size blowup.
   - Composes cleanly with retained homogeneous `.record_array` elements passed as
     arguments into guarded small-set dispatched factory closures (`ops[r.tag](r, ...)`,
     both reading and mutating record fields).
   - When `nil` or a non-callable value (`number`, `boolean`, `table`) reaches a call
     site (including OOB table indexing), emit an explicit guard that flushes prior
     stdout and exits nonzero with exact VM error bytes (`attempt to call a <type> value
     at <path>:<line>` plus full nested `stack traceback:` when inside helper calls).

3. **Register-packed multi-value return ABI, non-recursive call inlining, tail-frame reuse, loop versioning, loop register caching & constant div/mod strength reduction (`call_closure_proof.zig`, `call_closure_emit.zig`, `call_closure_ops.zig`):**
   - Return `k` typed values directly in SysV scratch registers (`rax, rdx, rcx, r8` /
     `xmm0..xmm3`, with tag/count metadata for dynamic/optional slots) — never hidden
     caller out-param structs.
   - Supports mixed `i64`, strict IEEE `binary64` (`-0.0`, `NaN`, `±Inf`, no FP
     reassociation), `bool`, optional `T | nil`, and closed-shape record/array refs
     (including `max_tuple_len = 32`, `max_params = 32`, and `.set_list` with
     `bc.all_results`).
   - Handles all `0..wanted` return slots, exact Lua nil-padding and extra-value discard,
     tail-position multi-return forwarding (`return f(...)`), multi-assignment
     (`local a, b, c = f(...)`), last-argument call forwarding (`g(x, f(...))`), and
     dynamic-count `print(f(...))` via a dedicated per-function multi-return spill area.
   - Bounded non-recursive helper/closure inlining (`code.len <= 160`,
     `own_frame_size <= 1024`, `max_inline_depth = 5`), including `can_fault = true`
     and `.parent_cell_field` callees: `InlineCtx` propagates the static `InlineFrame`
     call-site chain into `CustomFault`/`CallSite` so inlined faults restore saved I/O
     registers (`r13/r14/r15` via `loop_io_save_off`), flush prior stdout, and emit
     byte-identical nested `stack traceback:` frames. `can_fault` is recomputed cleanly
     from converged post-fixed-point facts.
   - **Preheader `all-int` loop versioning (General Rule #1):** Before an innermost
     numeric `for` loop (`lp.kind == .for_num`, `depth == 0`, no early exit, no loop-cell
     allocation) whose body (including fully-inlined callees) touches `.tagged` slots
     seeded from polymorphic `tonumber(arg[k]) or <int>` inputs, computes a monotone
     3-state closure (`VerKind = { exact_int, int_or_nil, none }`) over proto-scoped
     slots (`scope = 0xffff` for static cells and loop frame, `scope = proto_id` for
     inlined callees so sequential callees sharing `child_fb` never collide), emits a
     single non-throwing preheader `tag == int` guard on live-in versioned slots
     branching to the unmodified `.tagged` slow path if any live-in is float/nil, runs
     the fast path with pure unboxed `.int` (zero tag checks, zero helper calls, inline
     2-insn `int_or_nil` nil-guards, exact ceiling-reciprocal constant `%`/`//`, and full
     8-GP + 12-XMM `LoopRegCache` promotion), and writes back `(payload, tag = int)`
     once on fast-path exit. Already-pure `.int` loops emit zero versioning overhead.
   - **Inline `tag == int` fast path + constant-divisor magic-multiply for `.tagged` `%`
     and `//` (General Rule #2):** Even outside versioned loops (or on mixed loops),
     `.tagged` `%` and `//` check `tag == int` inline and use exact ceiling-reciprocal
     magic-multiply for compile-time constant positive integer divisors (or inline
     `cqo; idiv` for dynamic non-zero int divisors), falling back to the polymorphic
     helper only on float/mixed/zero/nil inputs.
   - **Strict Mahina integer-only bitwise semantics (`src/arith.zig`):** Bitwise binary
     (`&`, `|`, `~`, `<<`, `>>`) and unary `~` reject all floats (including integral
     floats such as `2.0` and `-0.0`) with `"number has no integer representation"`.
   - Unified `MultState` (with `min_count` for varying-arity `all_results` calls, enabling
     `is_inline_tail` on `all_results` tail passthroughs), safe tail-frame reuse
     (`canReuseTailFrame`), separate GP/pure-float non-main frame regions (`>= 128` B
     floor for pure floats), and zero stack/call overhead for inlined multi-return tail
     chains.
   - Hot innermost `for_num` `LoopRegCache` (8 callee-saved GP + 12 callee-saved XMM
     registers; automatically narrowed to `{r13, r14, r15, rbx}` + `xmm5..xmm15` when a
     loop uses `.tagged` helper calls or table indexing) across fully-inlined loop bodies.
     Promotes loop-carried locals, statically-addressed mutable capture-cell fields
     (`i64` & `f64`), single-counter unmodified pure-int `for_num` loops, and free-reg
     read-only invariants, using dynamic frequency weighting plus targeted `multret_off`
     banning.
   - Per-`FactoryCallSite` immutable `const_i64` propagation (`detectImmutableFactoryConsts`,
     verified write-free via `insWritesReg`): folds factory-captured constant divisors and
     multipliers directly into `emitBinary` exact ceiling-reciprocal `// k` / `% k`
     (`computeExactCeilRecip`, exact for all `0 <= u <= 2^63` including `minInt(i64)`).
   - Inline `vroundsd` `math.floor`, inline mixed `int`/`float` comparisons,
     single-`ucomisd` exact IEEE-754 `<, <=, >, >=` ordering, dead out-of-line function
     elimination (`e.fn_needed`), plus interned fault messages & shared cold traceback
     stubs in `call_closure_fault.zig`.

4. **Guaranteed tail-call elimination (`return f(...)`) & bounded non-tail recursion:**
   - Direct self-tail calls and mutually tail-recursive SCCs (`even`/`odd`, state machines)
     lower to argument shuffle + `jmp` with `O(1)` stack (tested to `524,288+` deep).
   - Non-tail recursion uses standard SysV calls with exact stack-depth error checking
     and nested `stack traceback:` diagnostics on overflow or inner runtime faults.

5. **Retained homogeneous closed-shape record arrays (`.record_array`) composing with closures:**
   - Contiguous unboxed AoS record slabs (`<= 32 KiB` stack fast path, else anonymous
     `mmap` + `munmap` on all exits), multi-literal field unification, optional `T | nil`
     fields with packed presence tracking, OOB `nil` guards, and composition with
     closure tables, guarded dispatch, and recursive helpers.

6. **Exact VM parity & safe refusal:**
   - Exact stdout/stderr/exit-code parity including 56-byte invalid UTF-8 `arg[k]` fault
     before stdout, exact `arg[k]` integer/float parsing, strict IEEE `-0.0`/`NaN`/`±Inf`,
     strict Mahina bitwise float rejection, overflow/OOM checks, zero leaked VMAs, and
     clean `error.Outside` refusal for unsupported constructs (`coroutine`, `pcall`,
     metatables, `rawequal`, dynamic global tables, `> 8`-target indirect dispatch tables).

## Gate 5A — Public & Unrelated Whole-Program Results (CPU 3, 9 reps)

Measured on CPU 3 (`../call-closure-v1-trial-runs/score5.8AzIBjlf/`, `9` reps each warm,
cold, compile; **24/24** Safe == Fast byte-identical ELFs; `SCORE_CHECK_OK`, **0 JIT
losses** across all 24 workloads — public warm `1.9×–45.1×`, cold `2.0×–39.6×`, unrelated
warm `1.7×–23.8×`, cold `2.5×–23.1×` vs `--jit-native`).

Disassembly of the Freeze #5 binaries confirmed both CLI-seeded (`tonumber(arg[2]) or 17`)
hot loops version cleanly into zero-call, zero-`idiv` register-cached loops:
- `call_factory_tagged_cli` fast loop (`0x9af..0x10a6`): **1,783 B / 382 insns** (vs slow
  path `7,177 B / 1,432 insns`), **`calls=0`**, **`idivs=0`**, **`imuls=6`**, full 8-GP
  `[r13,r14,r15,rbx,r8,r9,rdi,rsi]` + 12-XMM `[xmm4..xmm15]` `LoopRegCache` -> **17.19 ms
  warm / 17.24 ms cold** vs JIT 220.69 ms / 221.24 ms (**`12.8×` warm & cold**, `192 KiB`
  RSS, `3` syscalls).
- `call_multiret_tagged_cli` fast loop (`0x729..0x119c`): **2,675 B / 500 insns** (vs slow
  path `9,350 B / 1,816 insns`), **`calls=0`**, **`idivs=0`**, **`imuls=14`**, GP
  `[r13,r14,r15,rbx]` `LoopRegCache` -> **26.02 ms warm / 26.04 ms cold** vs JIT 438.88 ms
  / 438.34 ms (**`16.9×` warm / `16.8×` cold**, `192 KiB` RSS, `3` syscalls).

### Public workloads (`public.tsv`)

| Workload | Cand warm | JIT warm | Speedup (warm / cold) | Cand RSS | JIT RSS | Cand ELF | Syscalls (Cand / JIT) | Compile µs |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `call_dispatch_steps` | 4.58 ms | 40.89 ms | **8.9× / 9.0×** | 192 KiB | 4,360 KiB | 32,956 B | 3 / 61 | 1,168 |
| `call_factory_hot_loop` | 14.31 ms | 29.48 ms | **2.1× / 2.1×** | 192 KiB | 4,416 KiB | 10,082 B | 3 / 57 | 676 |
| `call_multiret_hot_loop` | 18.69 ms | 39.45 ms | **2.1× / 2.2×** | 192 KiB | 4,702 KiB | 10,286 B | 3 / 70 | 657 |
| `call_rec_arr_dispatch` | 2.07 ms | 93.10 ms | **45.1× / 39.6×** | 8,208 KiB | 150,290 KiB | 11,553 B | 7 / 4,200 | 676 |
| `call_indirect_factory_recs` | 0.56 ms | 23.12 ms | **41.3× / 33.1×** | 2,064 KiB | 40,644 KiB | 12,913 B | 7 / 1,104 | 711 |
| `call_factory_record_loop` | 29.63 ms | 1,001.66 ms | **33.8× / 33.5×** | 192 KiB | 4,496 KiB | 10,913 B | 3 / 55 | 781 |
| `call_factory_hot_jit` | 12.55 ms | 24.25 ms | **1.9× / 2.0×** | 192 KiB | 4,296 KiB | 9,417 B | 3 / 56 | 656 |
| `call_multiret_tail_loop` | 33.10 ms | 68.32 ms | **2.1× / 2.1×** | 192 KiB | 4,814 KiB | 11,247 B | 3 / 70 | 751 |
| `call_factory_fault_floor` | 10.14 ms | 236.40 ms | **23.3× / 23.6×** | 192 KiB | 5,606 KiB | 11,713 B | 3 / 118 | 769 |
| `call_multiret_vary_tail` | 9.43 ms | 180.32 ms | **19.1× / 19.3×** | 192 KiB | 4,960 KiB | 9,474 B | 3 / 74 | 713 |
| `call_factory_tagged_cli` | 17.19 ms | 220.69 ms | **12.8× / 12.8×** | 192 KiB | 5,070 KiB | 23,935 B | 3 / 90 | 834 |
| `call_multiret_tagged_cli` | 26.02 ms | 438.88 ms | **16.9× / 16.8×** | 192 KiB | 5,034 KiB | 26,642 B | 3 / 74 | 814 |
| `call_dispatch_m_small` | 0.13 ms | 1.73 ms | **13.9× / 18.5×** | 192 KiB | 5,376 KiB | 32,958 B | 3 / 94 | 1,185 |
| `call_dispatch_m_large` | 2.86 ms | 66.82 ms | **23.4× / 21.4×** | 2,068 KiB | 43,968 KiB | 32,958 B | 7 / 1,133 | 1,210 |
| `call_dispatch_skew` | 7.38 ms | 105.81 ms | **14.3× / 14.2×** | 2,068 KiB | 43,968 KiB | 32,955 B | 7 / 1,133 | 1,231 |
| `call_recurse_tail` | 4.07 ms | 29.41 ms | **7.2× / 6.8×** | 192 KiB | 3,590 KiB | 24,754 B | 3 / 51 | 982 |
| `call_recurse_nontail` | 1.66 ms | 7.08 ms | **4.3× / 4.8×** | 192 KiB | 4,600 KiB | 24,757 B | 3 / 72 | 952 |
| `call_recurse_combined` | 6.02 ms | 61.32 ms | **10.2× / 9.7×** | 192 KiB | 4,830 KiB | 24,758 B | 3 / 82 | 959 |
| `call_loop_detach_break` | 0.70 ms | 25.23 ms | **36.3× / 33.8×** | 1,152 KiB | 30,122 KiB | 11,437 B | 5 / 770 | 663 |

### Unseen private holdout (`private.tsv`, attested at `692ee0b1`)

All 10 unseen timed workloads plus 40/40 boundary/error checks (**50/50 PASS**) beat
`--jit-native` on both warm and cold CPU, with `0` refusals, `0` wrong outputs, `0` JIT
losses, and `0` non-blocking `previous` regressions (all 10 were `refused` by `previous`):

| Private ID | Cand warm | JIT warm | Speedup (warm / cold) | Cand RSS | JIT RSS | Cand ELF | Syscalls (Cand / JIT) | Compile µs |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `priv_23acec151e38` | 12.02 ms | 108.42 ms | **9.02× / 8.97×** | 192 KiB | 5,304 KiB | 21,458 B | 3 / 69 | 785 |
| `priv_4fb7178b9c63` | 7.16 ms | 117.20 ms | **16.37× / 16.83×** | 1,536 KiB | 27,320 KiB | 21,516 B | 11 / 726 | 1,025 |
| `priv_73655f7aeeeb` | 4.65 ms | 97.70 ms | **21.01× / 20.99×** | 192 KiB | 4,920 KiB | 26,931 B | 3 / 63 | 1,038 |
| `priv_743b973a0920` | 11.49 ms | 80.41 ms | **7.00× / 6.95×** | 192 KiB | 3,768 KiB | 15,071 B | 3 / 47 | 641 |
| `priv_81168d87819a` | 77.53 ms | 84.95 ms | **1.10× / 1.10×** | 192 KiB | 4,920 KiB | 23,805 B | 3 / 57 | 951 |
| `priv_9adb176c35ad` | 10.34 ms | 85.41 ms | **8.26× / 8.50×** | 960 KiB | 22,008 KiB | 15,990 B | 5 / 548 | 806 |
| `priv_bc5c04a5c277` | 33.62 ms | 70.67 ms | **2.10× / 2.14×** | 960 KiB | 5,688 KiB | 20,448 B | 13 / 75 | 726 |
| `priv_c9141571e3d8` | 36.02 ms | 76.29 ms | **2.12× / 2.14×** | 192 KiB | 4,920 KiB | 18,899 B | 3 / 63 | 722 |
| `priv_d867de51797e` | 43.40 ms | 53.65 ms | **1.24× / 1.23×** | 192 KiB | 4,920 KiB | 22,102 B | 3 / 57 | 803 |
| `priv_def49ee429f2` | 5.83 ms | 89.02 ms | **15.27× / 15.11×** | 192 KiB | 6,648 KiB | 13,857 B | 5 / 112 | 765 |

### Unrelated workloads (`unrelated.tsv`)

| Workload | Cand warm | Prev warm | JIT warm | Speedup vs JIT (warm / cold) | Cand RSS | Cand ELF | Syscalls (Cand / JIT) | Compile µs |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `interest` | 67 µs | 64 µs | 422 µs | **6.3× / 12.6×** | 192 KiB | 143,704 B | 4 / 53 | 591 |
| `random` | 60 µs | 57 µs | 435 µs | **7.2× / 15.4×** | 192 KiB | 143,552 B | 4 / 53 | 446 |
| `inventory` | 984 µs | 828 µs | 1,716 µs | **1.7× / 2.5×** | 3,072 KiB | 9,175 B | 6 / 73 | 285 |
| `quicksort_rec` | 6.76 ms | refused | 66.84 ms | **9.9× / 10.1×** | 960 KiB | 14,136 B | 13 / 94 | 727 |
| `event_pipeline` | 1.10 ms | refused | 26.18 ms | **23.8× / 23.1×** | 768 KiB | 11,637 B | 5 / 395 | 873 |

### Non-blocking `previous` regressions explained

- `call_factory_hot_loop` (`compile_ns`: `477 -> 676 µs`, `+199 µs`): `candidate`
  replaces legacy heap-closure codegen with whole-program capture-cell promotion,
  inlining, and `LoopRegCache`, making the emitted binary **`9.9×` faster warm**
  (`141.77 -> 14.31 ms`), **`17.1×` smaller ELF** (`172,296 -> 10,082 B`), and `3` vs
  `7` syscalls.
- `call_rec_arr_dispatch` (`compile_ns`: `497 -> 676 µs`, `+179 µs`): `candidate`
  replaces legacy heap-table/heap-closure codegen with contiguous unboxed AoS record
  slabs + guarded closure dispatch, making the emitted binary **`264.6×` faster warm**
  (`546.70 -> 2.07 ms`), **`137.7×` smaller Peak RSS** (`1.10 GiB -> 8.0 MiB`),
  **`14.4×` smaller ELF** (`166,416 -> 11,553 B`), and `7` vs `262,698` syscalls.
- `call_factory_record_loop` (`compile_ns`: `615 -> 781 µs`, `+166 µs`): `candidate`
  specializes returned-record closure factories with zero heap allocation, making the
  emitted binary **`12.1×` faster warm** (`359.56 -> 29.63 ms`), **`16.6×` smaller ELF**
  (`180,728 -> 10,913 B`), and `3` vs `7` syscalls.
- `call_factory_hot_jit` (`compile_ns`: `450 -> 656 µs`, `+206 µs`): `candidate`
  replaces legacy heap-closure codegen with inlined capture-cell register promotion,
  making the emitted binary **`21.5×` faster warm** (`270.32 -> 12.55 ms`), **`17.1×`
  smaller ELF** (`160,992 -> 9,417 B`), and `3` vs `7` syscalls.
- `call_factory_fault_floor` (`compile_ns`: `549 -> 769 µs`, `+220 µs`): `candidate`
  replaces legacy heap-closure codegen with inlined faulting factory closures, immutable
  divisor folding, inline `vroundsd`, and `LoopRegCache`, making the emitted binary
  **`9.2×` faster warm** (`93.76 -> 10.14 ms`), **`15.3×` smaller ELF**
  (`179,320 -> 11,713 B`), and `3` vs `7` syscalls.
- `call_multiret_vary_tail` (`compile_ns`: `472 -> 713 µs`, `+241 µs`): `candidate`
  replaces legacy codegen with fully inlined varying-arity multi-return + tail-passthrough
  `LoopRegCache`, making the emitted binary **`11.9×` faster warm** (`112.14 -> 9.43 ms`),
  **`16.9×` smaller ELF** (`160,280 -> 9,474 B`), and `3` vs `6` syscalls.
- `call_factory_tagged_cli` (`compile_ns`: `523 -> 834 µs`, `+311 µs`): `candidate`
  replaces legacy heap-closure codegen with preheader `all-int` loop versioning + full
  inlining + 8-GP/12-XMM `LoopRegCache`, making the emitted binary **`9.0×` faster warm**
  (`154.03 -> 17.19 ms`), **`7.4×` smaller ELF** (`176,432 -> 23,935 B`), and `3` vs `7`
  syscalls.
- `call_multiret_tagged_cli` (`compile_ns`: `506 -> 814 µs`, `+308 µs`): `candidate`
  replaces legacy codegen with preheader `all-int` loop versioning + proto-scoped inlined
  multi-return + `LoopRegCache`, making the emitted binary **`4.9×` faster warm**
  (`127.92 -> 26.02 ms`), **`6.2×` smaller ELF** (`164,096 -> 26,642 B`), and `3` vs `6`
  syscalls.
- `call_loop_detach_break` (`compile_ns`: `451 -> 663 µs`, `+212 µs`): `candidate`
  replaces legacy heap-closure codegen with whole-program capture-cell slabs, making
  the emitted binary **`65.4×` faster warm** (`45.52 -> 0.70 ms`), **`57.1×` faster
  cold**, **`45.1×` smaller Peak RSS** (`51,908 -> 1,152 KiB`), **`14.1×` smaller
  ELF** (`161,552 -> 11,437 B`), and **`81×` fewer syscalls** (`406 -> 5`).
- `interest`, `random`, and `inventory` emit **byte-identical ELFs** to `previous`
  (`143,704 B`, `143,552 B`, `9,175 B`); the tiny warm/cold deltas (`interest` warm
  `64 -> 67 µs` within `11 µs` spread; `random` warm `57 -> 60 µs` within `9 µs` spread;
  `inventory` warm `828 -> 984 µs` within `332 µs` spread, cold `1,000 -> 1,144 µs`
  within `450 µs` spread) are measurement noise on byte-identical binaries, and the
  `+142–190 µs` `compile_ns` deltas on `interest`/`random` reflect loading the slightly
  larger `aot-compile` binary when falling through to legacy codegen (`inventory`
  compile improved `288 -> 285 µs`).

## Gate 6 — Compile speed profile & Safe/Fast ELF byte-identity

Measured on CPU 3 (`../call-closure-v1-trial-runs/gate6_profile.mah`, run
`gate6.ouVorW3d/`, 12 alternating Safe/Fast pairs per fixture). All 24 public +
unrelated workloads plus the 3 compiling Gate 6 fixtures (**27/27**) emitted
**byte-identical ELFs** between Safe (`6befd274…`) and ReleaseFast (`eb3fba79…`).
All 4 refusal fixtures exited nonzero with `UnsupportedOperation` and **zero published
output**.

| Fixture | Refusal | Safe median µs (spread) | Safe peak KiB | Fast median µs (spread) | Fast peak KiB | ELF bytes | Safe == Fast |
|---|---|---:|---:|---:|---:|---:|---|
| `dispatch` | no | 1,208 (274) | 4,148 | 1,068 (169) | 3,772 | 32,944 | yes |
| `recurse` | no | 937 (100) | 3,956 | 815 (246) | 3,580 | 24,743 | yes |
| `large_closure_graph` | no | 3,869 (548) | 4,916 | 3,580 (259) | 4,348 | 97,858 | yes |
| `refuse_coroutine` | yes | 324 (56) | 2,804 | 178 (30) | 2,236 | 0 | n/a |
| `refuse_metatable_call` | yes | 311 (22) | 2,804 | 176 (20) | 2,236 | 0 | n/a |
| `refuse_pcall` | yes | 320 (60) | 2,804 | 168 (55) | 2,236 | 0 | n/a |
| `refuse_rawequal` | yes | 313 (27) | 2,804 | 178 (26) | 2,236 | 0 | n/a |

## Potential JIT transfer notes (no live JIT edits)

- **Flat unboxed upvalue-cell slabs for uniform loop-created closures:** In the VM/JIT,
  each loop-created closure allocates both a `Closure` and separate `UpValue` heap
  objects (`~612 B/closure` on `call_dispatch_m_large` vs `32 B/closure` here). Pooling
  uniform per-iteration captured cells into a flat slab cuts heap RSS by >20× and
  eliminates pointer-chasing stalls on indirect closure invocation.
- **Guarded small-set closure devirtualization:** When a hot call site observes a small
  bounded set of closure prototypes (`<= 8`), emitting a guarded tag/proto check +
  direct inlined/static target avoids indirect-call misprediction and closure header
  loads (matching the `1.65×–1.89×` swap win over indirect function pointers).
- **Register-packed multi-value returns & tail-call jump lowering:** Returning small
  homogeneous/mixed multi-value tuples in registers rather than writing back through
  Lua stack frames saves `21%–41%` on recursive multi-return workloads and enables
  `O(1)`-stack mutual tail-call chains.
- **Preheader `all-int` loop versioning & exact ceiling-reciprocal constant `%`/`//`:**
  A single preheader tag check on CLI-seeded `int | float` loop live-ins eliminates
  70–119 per-iteration tag checks, 180–273 boxed memory ops, and 6–10 out-of-line
  `mod`/`idiv` helper calls per iteration (`12.8×–16.9×` vs JIT), with inline
  `tag == int` magic-multiply as defense-in-depth on unversioned loops.
