# Closed-shape keyed records v1

Return one complete `entry.c` (include `"record.h"`) or GNU `entry.S` only,
never Zig, plus short notes on correctness, layout, time and memory. No tools,
external material or build directives. Linux SysV AMD64 x86-64-v3 (no AVX-512),
Ryzen 9 9900X.
GCC 13.3.0 -O3 -std=gnu17 -march=x86-64-v3 -fno-lto -falign-functions=64 -fno-stack-protector -fno-tree-loop-distribute-patterns -ffp-contract=off
static separate link. Export only `record_retained` and `record_churn`; no
imports, CRT, libc, constructors, undefined behavior, input recognition, caller
access outside supplied objects, runtime code generation or persistent state
across calls. Preserve callee-saved registers, stack alignment, DF and FP
controls (round to nearest even, gradual underflow, masked exceptions; sticky
flags ignored). Empty x87 stack on entry and return. Strict IEEE binary64
operations: no FMA contraction, fast math or reassociation.

Budgets: source <=1 MiB, executable text <=16384 bytes, immutable allocated
rodata <=16384 bytes, writable static storage including BSS <=65536 bytes,
stack <=64 KiB, 512 MiB address space and 10 CPU seconds per isolated stage.

Single thread; raw Linux syscalls allowed ONLY from the Phase 1 memory set:
`mmap` (9, anonymous private RW, no fixed address), `munmap` (11), optional
`mremap` (25, MAYMOVE), `madvise` (28). No `brk`, no files, no IO, no other
syscalls. **Zero syscalls** for `record_retained` with `n == 0` and for every
call to `record_churn`. Every acquired mapping must be released (`munmap`)
before returning, on both success and failure (zero leaked VMAs/bytes across
repeated calls).

## Shared arithmetic notation

- `wrap(x)`: wrapping two's-complement 64-bit signed arithmetic (`int64_t`).
- `nonneg(x)`: `(uint64_t)(x) & 0x7fffffffffffffffULL` (always in `[0, 2^63-1]`).
- `f64(x)`: exact conversion of `int64_t` `x` to IEEE 754 binary64.
- Floating-point `+`, `-`, `*` use strict IEEE 754 binary64 rounding in exact
  evaluation order. All finite values, `+-Inf`, and `-0.0` vs `+0.0` must match
  exact 64-bit bit patterns; any quiet/signaling `NaN` bit pattern is accepted
  when the exact IEEE result is `NaN`.
- `K = 6364136223846793005LL` (`0x5851f42d4c957f2d`).

Both functions model a closed-shape 5-field record `{id: int64_t, weight:
int64_t, scale: double, active: uint8_t (0/1), bonus: optional int64_t}`.
An absent `bonus` (`bonus_present == 0`) is distinct from a present `bonus == 0`:
absent values do not increment `bonus_count`, do not add to `sum_bonus`, and
default to `0` when read with fallback. Internal storage layout (AoS, SoA,
hybrid, bitsets, compact packing, stack fast path for small `n`, scalar
replacement) is completely up to you so long as observable outputs, memory
limits, and syscall rules match exactly.

## 1. `record_retained(const RetainedIn *in, RetainedOut *out)`

Validation before any allocation or syscall (do NOT modify `*out` on error):
1. If `in->passes == 0 || in->passes > 4 || (in->flags & ~1u) != 0`: return
   `RECORD_BAD_ARGS` (2).
2. If `(in->n >> 58) != 0` (i.e. `in->n > UINT64_MAX / 64`): return
   `RECORD_OVERFLOW` (1).
3. If `in->n == 0`: zero syscalls, write all-zero `*out` (`+0.0` for floats,
   `pad[0..4] = 0`), return `RECORD_OK` (0).
4. Acquire storage for `n` records. If allocation fails, release any partial
   mappings, leave `*out` untouched, and return `RECORD_OOM` (3). Must succeed
   for `n <= 262144` under the stated limits; do not artificially cap larger `n`.

**Phase A — Populate `i = 1..n` (1-based `int64_t i`):**
- `h = wrap(i * K + in->seed)`
- `row[i].id = wrap(i + (in->seed & 255))`
- `row[i].weight = (int64_t)((nonneg(h) % 97ULL) + 1ULL)`
- `row[i].scale = f64((i & 15) + 1) * in->factor`
- `row[i].active = (((h >> 8) & 3) == 0) ? 1 : 0`
- If `((h >> 10) & 3) == 0`:
  `row[i].bonus_present = 1`, `row[i].bonus = wrap(row[i].weight * 3 + (i & 31))`
- Else: `row[i].bonus_present = 0`.

**Phase B — Multi-pass update (`for pass = 1..in->passes`, 1-based `int64_t`):**
Let `full = ((in->flags & 1u) != 0)`.
- **Part B1 — Selective/full field pass (`for i = 1..n`):**
  - If `row[i].active != 0`:
    - `row[i].scale = row[i].scale + in->factor`
    - `t = (i + pass + in->seed) & 7`
    - If `t == 0`: if `row[i].bonus_present != 0` set `row[i].bonus_present = 0`;
      else set `row[i].bonus_present = 1` and `row[i].bonus = wrap(row[i].id + pass * 11)`.
    - Else if `row[i].bonus_present != 0`:
      `row[i].bonus = wrap(row[i].bonus + pass)`.
  - Else if `full`:
    - `row[i].scale = row[i].scale - in->factor`
    - `t = (i + pass + in->seed) & 7`
    - If `t == 0`: if `row[i].bonus_present != 0` set `row[i].bonus_present = 0`;
      else set `row[i].bonus_present = 1` and `row[i].bonus = wrap(row[i].id - pass * 7)`.
    - Else if `row[i].bonus_present != 0`:
      `row[i].bonus = wrap(row[i].bonus - pass)`.
- **Part B2 — Indexed partner dependency pass (`for i = 1..n`):**
  - Execute for row `i` if `full || row[i].active != 0`:
    - `mix = wrap(row[i].weight * 131 + i + in->seed + pass)`
    - `j = (nonneg(mix) % in->n) + 1` (1-based, `1 <= j <= n`)
    - Read `row[j]` BEFORE writing `row[i]` (matters when `j == i`):
      `j_id = row[j].id`, `j_weight = row[j].weight`,
      `jb = (row[j].bonus_present != 0) ? row[j].bonus : 0`.
    - `row[i].weight = wrap(row[i].weight + (j_weight & 63) + (jb & 31) + pass)`
    - `row[i].id = wrap(row[i].id + (j_id & 255) + jb)`.

**Phase C — Digest, probe and release (`for i = 1..n` in strict ascending order):**
- Initialize `sum_id = 0`, `sum_weight = 0`, `sum_bonus = 0`, `bonus_count = 0`,
  `active_count = 0`, `sum_scale = +0.0`.
- For `i = 1..n`:
  - `sum_id = wrap(sum_id + row[i].id)`
  - `sum_weight = wrap(sum_weight + row[i].weight)`
  - `sum_scale = sum_scale + row[i].scale`
  - If `row[i].active != 0`: `active_count += 1`
  - If `row[i].bonus_present != 0`: `bonus_count += 1`, `sum_bonus = wrap(sum_bonus + row[i].bonus)`.
- Probe: if `in->probe >= 1 && (uint64_t)in->probe <= in->n`, let `p = (uint64_t)in->probe`:
  `probe_present = 1`, `probe_id = row[p].id`, `probe_weight = row[p].weight`,
  `probe_scale = row[p].scale`, `probe_active = row[p].active`,
  `probe_bonus_present = row[p].bonus_present`,
  `probe_bonus = (row[p].bonus_present != 0) ? row[p].bonus : 0`.
  Otherwise `probe_present = 0` and all other `probe_*` fields are zero (`+0.0`).
- Zero `out->pad[0..4]`. Release all mappings before returning `RECORD_OK` (0).

## 2. `record_churn(const ChurnIn *in, ChurnOut *out)`

Validation (zero syscalls always; do NOT modify `*out` on error):
1. If `in->mode > 1`: return `RECORD_BAD_ARGS` (2).
2. If `in->n == 0`: write all-zero `*out` (`+0.0` for floats), return `RECORD_OK` (0).

Initialize `sum_int = 0`, `bonus_count = 0`, `active_count = 0`,
`sum_scale = +0.0`, `last_scale = +0.0`, `prev = in->seed`.
For `i = 1..in->n` (as `int64_t` via wrapping cast):
1. Construct short-lived 5-field record `r`:
   - `m = wrap((i ^ prev) * K + in->seed)`
   - `r.id = wrap(i + (prev & 255))`
   - `r.weight = (int64_t)((nonneg(m) % 31ULL) + 1ULL)`
   - `r.scale = f64(r.weight) * in->factor`
   - `r.active = (((m >> 6) & 1) != 0) ? 1 : 0`
   - If `((m >> 7) & 3) == 0`: `r.bonus_present = 1`, `r.bonus = wrap(r.id + r.weight * 3)`
   - Else: `r.bonus_present = 0`.
2. Update `r`:
   - If `in->mode == 0`:
     - If `r.active != 0`:
       - `r.scale = r.scale + in->factor`
       - If `r.bonus_present != 0`: `r.bonus = wrap(r.bonus + r.weight)`
       - Else if `(r.weight & 3) == 0`: `r.bonus_present = 1`, `r.bonus = wrap(r.weight * 5)`
   - Else (`in->mode == 1`):
     - If `r.active != 0`:
       - `r.scale = r.scale + in->factor`
       - If `r.bonus_present != 0`: `r.bonus_present = 0`
       - Else: `r.bonus_present = 1`, `r.bonus = wrap(r.id - r.weight)`
     - Else:
       - `r.scale = r.scale - in->factor`
       - `r.active = ((r.weight & 1) == 0) ? 1 : 0`
3. Accumulate (strict ascending `i = 1..n` order):
   - `bval = (r.bonus_present != 0) ? r.bonus : 0`
   - `contrib = wrap(r.id + r.weight * 7 + bval)`
   - `sum_int = wrap(sum_int + contrib)`
   - `prev = wrap(prev + contrib)`
   - `sum_scale = sum_scale + r.scale`
   - `last_scale = r.scale`
   - If `r.active != 0`: `active_count += 1`
   - If `r.bonus_present != 0`: `bonus_count += 1`.

Write `*out` and return `RECORD_OK` (0).

## Scoring

Callable judge: 1 warmup then 13 thread CPU samples across 44 regions covering
`retained` 0..262144 (10 anchors), `passes` 1..4, `churn` 0..524288 (10 anchors),
endpoints (`n = 0, 1`), published memory sizes (1024/32768/262144 retained,
4096/65536/524288 churn), selective (`flags=0`) vs full (`flags=1`), churn
`mode=0` vs `mode=1`, special FP (`-0.0`, subnormal, overflow to `Inf`), OOB
probes, and seeded mixed holdouts. Correctness preflight also tests `BAD_ARGS`,
`OVERFLOW`, forced `OOM` recovery, `NaN`/`+-Inf`, `INT64_MIN`/`INT64_MAX`,
present-zero `bonus`, ABI preservation and cumulative VMA leak exhaustion under
512 MiB `RLIMIT_AS`. Whole-process scoring wraps your object with identical
argument and output adapters to compare warm and verified cold CPU, peak RSS,
marginal bytes/record, stripped ELF bytes and `strace -c` syscall counts.
One independent attempt and one fresh private revision per participant, then
separate synthesis.
