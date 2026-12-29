# call-closure-v1

Implement `closure_dispatch` and `closure_recurse` from `closure.h` in one
freestanding C17 (`entry.c`, `#include "closure.h"`) or GNU x86-64 assembly
(`entry.S`, `.att_syntax` or `.intel_syntax noprefix`) translation unit for
Linux x86-64-v3 (no AVX-512), Ryzen 9 9900X, SysV AMD64 ABI, compiled with
GCC 13.3.0 -O3 -std=gnu17 -march=x86-64-v3 -fno-lto -falign-functions=64 -fno-stack-protector -fno-tree-loop-distribute-patterns -ffp-contract=off
and linked statically into a separate harness.

## Rules and Resource Limits

- Export **only** `closure_dispatch` and `closure_recurse` with external
  linkage. No libc calls, no external imports, no constructor/destructor
  sections, no inline build directives, no undefined behavior.
- Reentrant and stateless across calls. Preserve all SysV callee-saved
  registers (`rbx`, `rbp`, `r12`–`r15`), 16-byte stack alignment, direction flag
  (`DF = 0`), x87 empty stack, and FP control words (round-to-nearest-even,
  gradual underflow, masked exceptions; sticky flags ignored).
- Budgets: source `<= 1 MiB`, executable `.text <= 16384` bytes, immutable
  rodata `<= 16384` bytes, writable static/BSS `<= 65536` bytes, stack
  `<= 64 KiB` (hardware-guarded), `512 MiB` address space (`RLIMIT_AS`), and
  `10` CPU seconds per isolated stage.
- Allowed syscalls ONLY: Linux x86-64 `mmap` (9, anonymous private `PROT_READ |
  PROT_WRITE`, `addr = NULL`, `fd = -1`, `offset = 0`), `munmap` (11), optional
  `mremap` (25, `MREMAP_MAYMOVE`), and optional `madvise` (28). **`brk` (12) is
  forbidden.**
- **Zero-syscall requirements:**
  - `closure_dispatch` MUST issue zero memory syscalls when `m == 0` or on
    small stack-resident counts (e.g., `m <= 16` or your stack fast path).
  - `closure_recurse` MUST issue **zero memory syscalls** across all valid
    inputs (`n <= 131072`, `tail_steps <= 524288`) and execute strictly within
    the `64 KiB` stack budget.
- **Zero leaked mappings:** every `mmap` acquired by `closure_dispatch` MUST be
  released via `munmap` before returning on BOTH success (`CLOSURE_OK`) and
  every error path (`CLOSURE_CALL_ERR`, `CLOSURE_OOM`). Repeated calls under
  `512 MiB` `RLIMIT_AS` must never accumulate address space.
- All integer arithmetic is exact 64-bit two's-complement wrapping (`uint64_t`
  wrap converted back to `int64_t`). Every right shift `x >> k` is **unsigned
  64-bit logical right shift** `((uint64_t)x >> k)`, and every left shift
  `x << k` is `((uint64_t)x << k)`.
- All floating-point arithmetic is strict IEEE 754 `binary64` in the exact
  evaluation order specified below (no contraction/FMA, no reassociation).
  Preserve signed zero (`-0.0`), subnormals, `±Inf`, and `NaN` bit-identically
  (any `NaN` payload matches any `NaN`).
- Internal representation is completely yours to choose: tag-switch vs indirect
  function pointers, flat closure structs vs separate capture-cell slabs,
  AoS vs SoA vs hybrid layouts, stack fast paths, register-packed internal
  calling conventions, tail-call jump elimination, or compact non-tail frames.

## Common Helpers

- Constant `K = 6364136223846793005LL` (`0x5851f42d4c957f2dULL`).
- `nonneg(x) = (uint64_t)x & 0x7fffffffffffffffULL` (63-bit unsigned value).

---

## Export 1: `closure_dispatch(const DispatchIn *in, DispatchOut *out)`

### Validation Precedence

Check in this exact order:

1. **`CLOSURE_BAD_ARGS` (2):** `in == NULL`, `out == NULL`,
   `in->rounds < 1 || in->rounds > 4`, or `(in->flags & ~3u) != 0`. Leave
   `*out` untouched (if non-NULL).
2. **`CLOSURE_OVERFLOW` (1):** `in->m >= (1ULL << 58)` or
   `in->steps >= (1ULL << 58)`. Leave `*out` untouched.
3. **`CLOSURE_CALL_ERR` (4):** triggered during Phase A below if a `NULL`
   (non-callable) dispatch slot is selected on 1-based step `s`. On this error,
   release any acquired mappings, zero every byte of `*out`, set
   `out->fault_step = s`, and return `CLOSURE_CALL_ERR`. Note that Phase A runs
   before Phase B allocation, so a Phase A `CALL_ERR` takes precedence over
   Phase B `OOM`.
4. **`CLOSURE_OOM` (3):** if memory allocation for Phase B's `m` detached
   closure cells fails. Release any acquired mappings, leave `*out` untouched,
   and return `CLOSURE_OOM`. Must succeed for all `m <= 65536` under `512 MiB`
   `RLIMIT_AS`.

### Phase A: Two Independent Sibling-Closure Factories and Guarded 4-Way Dispatch

Each factory `make_pair(init_acc, init_limit, init_scale)` owns four shared
mutable capture cells `(acc: int64_t, limit: int64_t, scale: double, hits:
uint64_t = 0)` shared by a sibling pair `(step_fn, adjust_fn)`:

- `step_fn(delta, factor)`:
  - `hits = hits + 1`
  - `acc = acc + delta + (limit & 63)` (wrapping `int64_t`)
  - if `acc > limit` (signed `int64_t` comparison):
    - `acc = acc - limit` (wrapping `int64_t`)
    - `scale = scale + factor`
  - else:
    - `scale = scale - (factor * 0.5)`
  - return `acc`
- `adjust_fn(delta, factor)`:
  - `hits = hits + 1`
  - `limit = limit + (delta & 127) - 32` (wrapping `int64_t`)
  - if `limit < 64` (signed): `limit = 64 + (limit & 63)`
  - `acc = acc ^ (((uint64_t)delta << 3) + hits)` (64-bit bitwise XOR)
  - `scale = scale + (factor * 0.25)`
  - return `acc + limit` (wrapping `int64_t`)

Construct two independent factory instances:

- Factory 0 `(f0_step, f0_adj)`:
  - `acc0 = in->seed`
  - `limit0 = (int64_t)((nonneg(in->seed * K + 1) % 4096) + 256)`
  - `scale0 = in->factor` (exact IEEE bits)
  - `hits0 = 0`
- Factory 1 `(f1_step, f1_adj)`:
  - `acc1 = in->seed ^ K`
  - `limit1 = (int64_t)((nonneg(in->seed * K + 2) % 4096) + 256)`
  - `scale1 = -in->factor` (IEEE unary negation, flips sign bit)
  - `hits1 = 0`

Populate 4 dispatch slots: `slot[0] = f0_step`, `slot[1] = f0_adj`,
`slot[2] = f1_step`, `slot[3] = ((in->flags & 1u) != 0) ? NULL : f1_adj`.

Initialize `last = in->seed`. For `s = 1 .. in->steps` in strict ascending
order:

- `mix = last * 131 + (int64_t)s + (int64_t)((uint64_t)in->seed << 1)`
  (wrapping `int64_t`)
- If `(in->flags & 2u) == 0`:
  - `tag = (uint32_t)((uint64_t)mix & 3ULL)`
- Else:
  - `tag = (uint32_t)((((uint64_t)mix >> 1) + (s & 3ULL)) & 3ULL)`
- `delta = (int64_t)(((uint64_t)mix >> 2) & 255ULL) - 128`
- If `slot[tag] == NULL`: zero `*out`, set `out->fault_step = s`, release any
  mappings, and return `CLOSURE_CALL_ERR` (4).
- Otherwise invoke `last = slot[tag](delta, in->factor)`.

### Phase B: Loop-Detached Per-Iteration Closures (`1..m` x `rounds`)

If `in->m > 0`:

1. Allocate storage for `m` distinct closures `closures[1..m]`. For `i = 1 .. m`
   in strict ascending order, initialize closure `i`'s detached mutable capture
   cells using `last` from Phase A:
   - `h = (int64_t)i * K + in->seed + last` (wrapping `int64_t`)
   - `cell[i].acc = (int64_t)i + (h & 511) - 256` (wrapping `int64_t`)
   - `cell[i].step = (int64_t)((nonneg(h) % 61) + 3)` (in `3..63`)
   - `cell[i].scale = (double)((i & 15ULL) + 1ULL) * in->factor`
   - `cell[i].hits = 0`
2. For `r = 1 .. in->rounds` in strict ascending order:
   - For `i = 1 .. in->m` in strict ascending order:
     - `u = nonneg(last * 131 + (int64_t)i + in->seed + (int64_t)r)`
     - `idx = (u % in->m) + 1` (1-based index in `1..m`)
     - `arg_x = (int64_t)(((uint64_t)last >> 3) & 127ULL) - 64`
     - Invoke `closures[idx](arg_x, r, in->factor)`:
       - `cell[idx].hits = cell[idx].hits + 1`
       - `cell[idx].acc = cell[idx].acc + arg_x + cell[idx].step * (int64_t)r`
         (wrapping `int64_t`)
       - If `((cell[idx].acc + (int64_t)cell[idx].hits) & 1) == 0`:
         - `cell[idx].scale = cell[idx].scale + in->factor`
       - Else:
         - `cell[idx].scale = cell[idx].scale - (in->factor * 0.5)`
       - `last = cell[idx].acc`

### Phase C: Final Aggregates, Probe, and Cleanup

- `out->sum_acc = acc0 + acc1` (wrapping `int64_t`)
- `out->sum_limit = limit0 + limit1 + last` (wrapping `int64_t`)
- `out->total_hits = hits0 + hits1` (wrapping `uint64_t`)
- `out->sum_scale = (0.0 + scale0) + scale1` (strict left-to-right IEEE
  `binary64` starting from `+0.0`)
- For `i = 1 .. in->m` in strict ascending order:
  - `out->sum_acc = out->sum_acc + cell[i].acc` (wrapping `int64_t`)
  - `out->total_hits = out->total_hits + cell[i].hits` (wrapping `uint64_t`)
  - `out->sum_scale = out->sum_scale + cell[i].scale` (strict left-to-right
    IEEE `binary64`)
- Probe:
  - If `in->probe >= 1 && (uint64_t)in->probe <= in->m`:
    - `out->probe_present = 1`
    - `out->probe_acc = cell[in->probe].acc`
    - `out->probe_scale = cell[in->probe].scale`
    - `out->probe_hits = cell[in->probe].hits`
  - Else:
    - `out->probe_present = 0`
    - `out->probe_acc = 0`
    - `out->probe_scale = +0.0` (bits `0x0000000000000000`)
    - `out->probe_hits = 0`
- `out->fault_step = 0`, `out->pad[0..6] = 0`.
- Release ALL acquired mappings before returning `CLOSURE_OK` (0).

---

## Export 2: `closure_recurse(const RecurseIn *in, RecurseOut *out)`

### Validation Precedence

1. **`CLOSURE_BAD_ARGS` (2):** `in == NULL`, `out == NULL`, `in->mode > 1`, or
   `in->pad != 0`. Leave `*out` untouched.
2. **`CLOSURE_OVERFLOW` (1):** `in->tail_steps >= (1ULL << 58)` or
   `in->n > (1ULL << 28)`. Leave `*out` untouched.
3. **`CLOSURE_OOM` (3):** reserved if an implementation allocates optional
   scratch that fails (leave `*out` untouched). Valid inputs up to
   `n <= 131072` and `tail_steps <= 524288` MUST succeed with zero memory
   syscalls within the `64 KiB` stack budget.

### Part 1: 3-State Mutual Tail-Call Chain (`tail_steps`)

Three mutually tail-calling states `state_a`, `state_b`, `state_c` take
`(rem: uint64_t, sum: int64_t, peak: int64_t, scale: double)` and return a
3-value tuple `(sum: int64_t, peak: int64_t, scale: double)`.

Start with `state_a(in->tail_steps, in->seed, in->seed, in->factor)`.
If `rem == 0` in any state, return `(sum, peak, scale)` immediately. Otherwise:

- **`state_a(rem, sum, peak, scale)`:**
  - `v = (int64_t)(((uint64_t)(sum * 5 + (int64_t)rem)) & 255ULL) - 120`
  - `sum2 = sum + v` (wrapping `int64_t`)
  - `peak2 = (sum2 > peak) ? sum2 : peak` (signed)
  - `scale2 = scale + in->factor`
  - If `((uint64_t)sum2 & 1ULL) == 0`: tail-call `state_b(rem - 1, sum2, peak2, scale2)`
  - Else: tail-call `state_c(rem - 1, sum2, peak2, scale2)`
- **`state_b(rem, sum, peak, scale)`:**
  - `v = (int64_t)(((uint64_t)(sum * 3 - (int64_t)rem)) & 127ULL) - 60`
  - `sum2 = sum - v` (wrapping `int64_t`)
  - `peak2 = (sum2 > peak) ? sum2 : peak` (signed)
  - `scale2 = scale - (in->factor * 0.5)`
  - If `(((uint64_t)sum2 >> 1) & 1ULL) == 0`: tail-call `state_c(rem - 1, sum2, peak2, scale2)`
  - Else: tail-call `state_a(rem - 1, sum2, peak2, scale2)`
- **`state_c(rem, sum, peak, scale)`:**
  - `v = (int64_t)(((uint64_t)(sum ^ (int64_t)rem)) & 63ULL) + 1`
  - `sum2 = (in->mode == 0) ? (sum + v) : (sum - v)` (wrapping `int64_t`)
  - `peak2 = (sum2 > peak) ? sum2 : peak` (signed)
  - `scale2 = (in->mode == 0) ? (scale + (in->factor * 0.25)) : (scale - (in->factor * 0.25))`
  - If `(((uint64_t)sum2 >> 2) & 1ULL) == 0`: tail-call `state_a(rem - 1, sum2, peak2, scale2)`
  - Else: tail-call `state_b(rem - 1, sum2, peak2, scale2)`

Store the returned 3-tuple into `out->tail_sum`, `out->tail_peak`,
`out->tail_scale`.

### Part 2: Bounded Divide-and-Conquer 3-Value Recursion (`n`)

Let `base = out->tail_sum`. If `in->n == 0`:

- `out->tree_sum = 0`
- `out->tree_peak = 0`
- `out->tree_scale = +0.0` (bits `0x0000000000000000`)

Otherwise evaluate `reduce(1, in->n)` returning `(sum: int64_t, peak: int64_t,
scale: double)`:

- **Base case (`lo == hi`):**
  - `h = (int64_t)lo * K + base + in->seed` (wrapping `int64_t`)
  - `w = (int64_t)(nonneg(h) & 511ULL) - 256`
  - `s = (double)((lo & 15ULL) + 1ULL) * in->factor`
  - If `in->mode == 1 && (lo & 1ULL) == 0`: `s = -s` (IEEE unary negation)
  - Return `(w, w, s)`
- **Recursive case (`lo < hi`):**
  - `mid = lo + ((hi - lo) >> 1)`
  - `(lsum, lpeak, lscale) = reduce(lo, mid)`
  - `(rsum, rpeak, rscale) = reduce(mid + 1, hi)`
  - `mix = (int64_t)(((uint64_t)(lsum ^ rsum)) & 31ULL) - 16`
  - `sum = lsum + rsum + mix` (wrapping `int64_t`)
  - `cand = (lpeak > rpeak) ? lpeak : rpeak` (signed)
  - `peak = (sum > cand) ? sum : cand` (signed)
  - If `in->mode == 0`:
    - `scale = lscale + rscale` (strict IEEE binary64 tree sum)
  - Else:
    - `scale = (lscale - rscale) + (in->factor * 0.125)` (strict IEEE binary64)
  - Return `(sum, peak, scale)`

Store the root 3-tuple into `out->tree_sum`, `out->tree_peak`,
`out->tree_scale`, and return `CLOSURE_OK` (0).

## Evaluation

Scored across 46 regions spanning `m = 0..65536`, `steps = 0..524288`,
`rounds = 1..4`, skewed dispatch, `tail_steps = 0..524288`, `n = 0..131072`,
mode 0/1, endpoints (`0, 1`), special `binary64` (`-0.0`, subnormal, `NaN`,
`±Inf`), `INT64_MIN`/`INT64_MAX` wraps, OOB probes, `BAD_ARGS`, `OVERFLOW`,
`CALL_ERR`, `OOM` recovery, repeated VMA-leak checks under `512 MiB` `RLIMIT_AS`,
and seeded holdouts. Whole-process scoring measures warm and cold file-cache
CPU, peak RSS, marginal bytes per detached closure, stripped ELF size, and
completed syscalls.
