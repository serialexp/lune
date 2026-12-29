# Call and closure — Gate 4 bounds, controlled swaps, and general compiler rules

Finite exact bounds (`aot/bounds/call-closure-v1/search.zig`, `zig test` 4/4 pass), eight controlled single-axis swaps (`aot/bounds/call-closure-v1/swap.mah`), and Rule Z-6 separation between unconstrained blind-packet ceilings and general compiler-transferable Phase 2B rules. All measurements on CPU 3, serial, `seed = 258641010`, 5 processes x 13 sessions + whole-process warm/cold/RSS/syscalls (`46/46` parity, `0` JIT losses across every single entry and swap).

## 1. Exact Finite Grammar & Resource Floors (`aot/bounds/call-closure-v1/search.zig`)

1. **Detached Closure Capture-Cell Layout (`Bell(4) = 15` partitions):**
   - Because Phase B dispatches `m` loop-detached closures in random data-dependent order touching `{acc, scale, hits, step}` on every invocation, every distinct non-empty array group adds one random cache-line miss (`random_call_lines = live_groups`).
   - **General unboxed floor (no range-packing):** contiguous **32 B/cell AoS** `{acc: i64, scale: f64, hits: u64, step: i64}` uniquely minimizes random cache lines (`1` line, `0` pointer chases, `2,048 KiB` at `m = 65,536`, `m <= 1024` in 32 KiB stack at `0` memory syscalls). If `step` is proven small immutable (`u8`), AoS tightens to **24 B/cell** (`1,536 KiB` at `m = 65,536`, `m <= 1365` on stack).
   - **Pure 4-array SoA (`32 B/cell`):** `4` random cache lines per invocation.
   - **Separate boxed heap cell (`48 B/cell`):** `{tag, env*}` header (`16 B`) + heap cell (`32 B`) pays `2` random cache lines, `1` dependent pointer chase, and `+50%` RAM (`3,072 KiB` at `m = 65,536`).
   - **Benchmark-specific packed floors (Rule Z-6 excluded):** `16 B/cell` (`narrow_16`, `1,024 KiB`) and `8 B/cell` (`exact_unit_8`, `512 KiB`, exact dyadic `factor` only).
2. **Stack Fast-Path Syscall Floor (under 64 KiB stack limit):**
   - `m = 0`: `0` memory syscalls (`3` total process syscalls: `execve` / `write` / `exit_group`).
   - Bounded **32 KiB stack scratch** covers up to `m <= 1024` at `32 B/cell` (or `m <= 1365` at `24 B/cell`) with `0` memory syscalls (`3` total syscalls). Above that, `1 mmap + 1 munmap` (`5` total syscalls) is the Linux anonymous-memory floor.
3. **Guarded Small-Set Dispatch (`dispatch_steps` / Phase A):**
   - Indirect function-pointer call (`call [tbl + tag*8]` + env pointer in memory) adds call/ret overhead, memory loads/stores for sibling cells, and indirect branch mispredictions.
   - Direct inlined small-set tag-switch keeps sibling capture cells in registers and eliminates call/ret overhead (`~4.5–5.5 cycles/step` on Zen 5 when predictable; `1,108 µs` for `524,288` steps = `~2.11 ns/step`).
   - Branchless `cmov` + SIMD `v2d` scale update removes data-dependent branch mispredictions on high-entropy skewed dispatch (`dispatch-skew=65536`), at the cost of evaluating both arms when branches are predictable (`+248 µs` slower on `dispatch-steps=524288`).
4. **Multi-Value Return ABI & Recursion Floors (`closure_recurse`):**
   - **Tail-call elimination:** Non-tail `call` at `tail_steps = 524,288` needs `>= 8 MiB` stack (`128x` over the `64 KiB` limit -> illegal). Tail elimination (`O(1)` stack, `0` memory syscalls) lowers to `381 µs` (`0.73 ns/step`, `~3.8 cycles/step` on Zen 5) with a general branchless state loop (`direct32`), `416 µs` with a switch trampoline (`outparam`), and `463 µs` with direct `jmp` threading (`own`).
   - **Non-tail divide-and-conquer (`n = 131,072`, depth `18`, `131,071` joins):**
     - **General recursion lower bound:** `Omega(n)` leaf evaluations + `n - 1` joins (`>= 0.5–2.0 ns/leaf` scalar/SIMD without periodicity collapse).
     - **Return ABI:** Register-packed `(rax, rdx, xmm0)` requires `608 B` peak stack (`19 * 32 B`) and `6` memory ops/join (`786K` total), vs caller out-param struct (`Tri *out`) requiring `1,520 B` stack (`2.5x`) and `15` memory ops/join (`2.5x`).
     - **Benchmark-specific periodicity floor (Rule Z-6 excluded):** `O(log n)` mod-512/mod-16 DP + `256`-step tail cycle-skipping drops `recurse-tail=524288` to `551 ns` and `recurse-n=131072` to `681 ns`.

## 2. Controlled Single-Axis Swaps (`aot/bounds/call-closure-v1/swap.mah`)

Every swap varies one axis on the exact same baseline (`own` for stack threshold; `aos32` / `direct32` for layout, dispatch, and multi-return ABI):

| Controlled Swap (Axis Isolated) | Key Region | Baseline ns | Swapped ns | Paired Delta | Faster | Whole-Process Effect | Verdict |
|---|---|---:|---:|---:|---:|---|---|
| `stack1024` vs `own` (32 KiB stack cutoff) | `dispatch-m=1024` | 20568 | 16160 | `-4408` | 16/16 | `5 -> 3` syscalls | **Keep:** 32 KiB bounded stack scratch removes `mmap`/`munmap` for small closure arrays |
| `nostack` vs `own` (always `mmap`) | `dispatch-m=1024` | 20533 | 20684 | `+85` | 7/16 | `5` syscalls across `m <= 512` too | **Reject:** always-mmap hurts every small `m` (`18` losses vs `4` wins) |
| `soa32` vs `aos32` (4-array SoA vs 32 B AoS) | `dispatch-m=65536` | 1486820 | 1641444 | `+153452` | 0/16 | `+10.3%` slower; `10/25/11` | **Reject SoA for random closure dispatch:** AoS strictly wins (`1` vs `4` cache lines) |
| `boxed48` vs `aos32` (separate heap cell ptr chase) | `dispatch-m=65536` | 1475964 | 2732057 | `+1255145` | 0/16 | `+85.0%` slower, RSS `1920 -> 3072 KiB` (`+60%`) | **Reject boxed per-closure heap cells:** flat contiguous cell slab wins by `1.85x` speed & `1.6x` RAM |
| `direct32` vs `indirect` (inlined 4-way switch vs `call [tbl+tag*8]`) | `dispatch-steps=524288` | 1822860 | 1108151 | `-713352` | 16/16 | `1.65x` faster (`1.89x` at `m=1024`); `36/5/5` | **Keep:** small-set guarded tag-switch with register-promoted sibling cells destroys indirect calls |
| `direct32` vs `aos32` (direct switch vs scalar `cmov`) | `dispatch-steps=524288` | 1677242 | 1108958 | `-568210` | 16/16 | `1.51x` faster (`1.16x` on skew); `34/0/12` | **Keep:** direct tag-switch beats scalar `cmov` (`34/0/12`) and is simpler to emit generally |
| `outparam` vs `aos32` (hidden `Tri *out` + switch trampoline vs `(rax,rdx,xmm0)` + branchless tail) | `recurse-n=131072` / `recurse-mode1=131072` / `recurse-tail=524288` | 257298 / 392260 / 380633 | 363145 / 474670 / 416395 | `+106400` / `+82140` / `+35712` | 0/16 / 0/16 / 0/16 | `+41.4%` / `+20.9%` / `+9.4%` slower | **Keep:** register-packed multi-return `(rax, rdx, xmm0)` + tight tail elimination |

## 3. Unconstrained Synthesis vs General Compiler Witness vs JIT

| Implementation | `dispatch-m=1024` ns | `dispatch-m=65536` ns | `dispatch-skew=65536` ns | `dispatch-steps=524288` ns | `recurse-tail=524288` ns | `recurse-n=131072` ns | `recurse-mode1=131072` ns | `dispatch-m=65536` warm/cold us | Peak RSS (KiB) | calls | ELF B |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `--jit-native` (baseline) | – | – | – | – | – | – | – | 50625 / 51527 | 44020 | 1132 | 40.6M |
| Own (`entry.S`, 32 B AoS, `divq`, direct switch) | 20428 | 1775445 | 3222014 | 1279015 | 463047 | 241613 | 377387 | 1928 / 1922 | 1920 | 5 | 17712 |
| **General Witness (`direct32`, 0 bench tricks)** | **15208** | **1471055** | **2880595** | **1107895** | **381425** | **254687** | **383668** | **1592 / 1624** | **1920** | **5** | **20136** |
| Neon R1 (16 B, AVX2 tree, no mod-512 int DP) | 19046 | 1066097 | 2856540 | 1687511 | 383639 | 70602 | 165800 | 1198 / 1251 | 960 | 5 | 25712 |
| Claude R2 (SoA 16 B, `v2d` Phase A, cycle/DP) | 16591 | 909173 | 1618822 | 1365518 | 1613 | 2284 | 2254 | 1062 / 1109 | 960 | 5 | 30984 |
| Codex R2 (8 B exact-unit, cycle/pow2) | 16080 | 819414 | 2299648 | 1117473 | 561 | 1252 | 1292 | 926 / 1015 | 384 | 5 | 28104 |
| Synthesis (8 B pre-shifted + `v2d` + cycle/pow2) | 15499 | 639608 | 1350029 | 1353134 | 551 | 681 | 681 | 708 / 737 | 384 | 5 | 31968 |

**Remaining gap analysis:**
- Our 100% general compiler witness `direct32` (zero benchmark tricks, full 64-bit unboxed 32 B/cell AoS, true recursive `call`) **already beats `--jit-native` by `25.6x–93.7x` on warm CPU** and cuts Peak RSS by **`22.9x`** (`1.92 MiB` vs `44.0 MiB`) and syscalls by **`226x`** (`5` vs `1,132`) — AND even beats unconstrained Synthesis on `dispatch-steps=524288` (`1.108 ms` vs `1.353 ms`) and `dispatch-m=1024` (`15.2 µs` vs `15.5 µs`)!
- The remaining gap between `direct32` and unconstrained Synthesis (`2.3x` on `dispatch-m=65536`, `2.1x` on `dispatch-skew=65536`, `~370x–690x` on `recurse-*`) comes **almost entirely** from five **benchmark-specific** tricks that MUST be **excluded under Rule Z-6**:
  1. `skip_lock` (`131 * -555 + 1 == 0 mod 1024`) + `add_many` binade-jumping,
  2. `exact_units(factor)` 8 B/cell dyadic-factor integer coefficient compression & 16 B/cell 57-bit range-packed `acc` omitting `hits`,
  3. Pre-shifted `v = acc + step * r - 64` round-specific algebra,
  4. `256`-step modular cycle-skipping in `tail_exact`/`tail_long`,
  5. Mod-512/mod-16 periodicity DP & power-of-two sibling collapse in `reduce_power`/`reduce_periodic`.
- The ONE remaining general gap worth noting for future work (not benchmark-specific): leaf-coarsened SIMD reduction (Neon R1's `70.6 µs` vs `direct32`'s `255 µs` on `recurse-n=131072`) and exact 63-bit reciprocal modulo (already included in `direct32`, worth `-321 µs` vs `divq`!).

## 4. Proposed General Phase 2B Compiler Rules (for Gate 5A Sign-Off)

1. **Whole-Program Closure & Capture-Cell Analysis (Static Closed Call Graph):**
   - Classify every local function / closure into:
     - **Pure / non-capturing local function** (direct static `call`, zero env allocation),
     - **Non-escaping / single-instance sibling closures** (e.g. factory returning `{step, adjust}` sharing mutable upvalues `acc, limit, scale, hits`): promote shared capture cells into registers / caller stack frame — **zero heap allocation, zero indirection**!
     - **Loop-detached uniform closure arrays** (`for i = 1, m do fns[i] = function(...) ... end`): allocate **ONE contiguous flat unboxed AoS capture-cell slab** (`8 B` per unboxed `i64`/`f64`/`bool` captured upvalue, `0` closure headers, `0` per-closure heap objects, `0` pointer chases). Use bounded **32 KiB stack scratch** when `m * cell_bytes <= 32768` (`0` memory syscalls), else single anonymous `mmap` + `munmap` on all exits (reusing Phase 1/2A Linux OS-shim + overflow/OOM guards; `MADV_HUGEPAGE`/`MADV_POPULATE_WRITE` only at natural `>= 2 MiB`).
     - **Shared mutable capture cells** across sibling closures returned by a factory: store one shared capture-cell struct per factory instance (promoted to registers/stack when factory count is statically bounded and non-escaping, or one flat AoS slab of shared factory cells when created in a loop).
2. **Guarded Small-Set Closure Dispatch:**
   - When a call site invokes a value whose whole-program candidate closure set is small and statically known (e.g. `<= 8` function prototypes, optionally including `nil` / non-callable):
     - Emit a **guarded direct tag-switch** (`cmp tag, k; je target_k`) with inlined/direct specialized bodies (beats indirect `call [tbl + tag*8]` by `1.65x`–`1.89x` in controlled swaps!).
     - When `nil` or a non-callable value is in the possible set, emit an explicit guard before invocation that flushes prior stdout and exits nonzero with exact VM error diagnostics (`attempt to call a nil value` / `attempt to call a <type> value` + exact source line).
3. **Register-Packed Multi-Value Return ABI:**
   - For internal whole-program functions returning `k` statically typed values (`k <= 4` GP + `<= 4` XMM, e.g. `(i64, i64, f64)` -> `(rax, rdx, xmm0)`): return directly in SysV scratch registers (`rax, rdx, rcx, r8` for GP; `xmm0..xmm3` for FP), NEVER via hidden caller out-param structs (proved `1.21x`–`1.41x` faster and `2.5x` smaller recursive stack frames in `outparam` vs `aos32`!).
   - Support mixed `i64`, strict IEEE `binary64` (`-0.0`, `NaN`, `±Inf`, no FP reassociation), `bool`, optional `T | nil`, and closed-shape record references across multi-return calls and assignments (`local a, b, c = f(...)`), including return-count adjustment (missing values -> `nil`, extra values discarded).
4. **Guaranteed Tail-Call Elimination (`return f(...)`):**
   - Lower direct self-tail calls and mutually tail-recursive SCCs (`return state_a(...)` / `return state_b(...)` / `return state_c(...)`) with **zero stack growth** (`O(1)` stack via direct `jmp` / register-carried loop over the SCC, verified safe for `>= 524,288` steps under `64 KiB` stack!).
   - Preserve exact evaluation order (evaluate all arguments before overwriting parameters) and handle tail calls returning multiple values cleanly.
5. **Bounded Non-Tail Recursion & Strict Refusal Boundary:**
   - Emit compact native `call`/`ret` frames (`<= 32–48 B/frame`) with register-packed multi-returns for non-tail recursion (direct and mutual), checking stack/overflow cleanly and preserving exact strict left-to-right IEEE `binary64` and wrapping `i64` evaluation order.
   - **Explicitly EXCLUDE all benchmark-specific tricks** (Rule Z-6): NO range-narrowed bit-packing of captured `i64`s, NO dyadic `factor` exact-unit compression, NO `skip_lock` / modular cycle-skipping, NO mod-512/mod-16 tree memoization.
   - **Refusal boundary:** Refuse cleanly with `op + line` on programs outside the proven static closed-call-graph domain (dynamically constructed / escaping unbounded closure graphs with heterogeneous unknown targets, vararg `...` forwarding not statically resolvable, coroutines, metatables/`__call`, `load`/`pcall`). Never silently route new closure/recursion programs through untrialed legacy leaves!
