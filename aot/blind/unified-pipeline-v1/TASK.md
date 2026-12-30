# Composed object stores, sparse maps, directional stencils, and exact numeric kernels

Implement all five exports declared in `unified.h` for Linux x86-64-v3, System V AMD64 ABI. Submit a single `entry.c` (GNU C17) or `entry.S`. The entry is freestanding, has no CRT, libc, undefined symbols, external dependencies, or writable static state. C flags include `-O3 -std=gnu17 -march=x86-64-v3 -fno-pie -no-pie -ffreestanding -nostdlib -fno-stack-protector -fno-tree-loop-distribute-patterns -ffp-contract=off`. Preserve callee-saved registers, direction flag, floating-point control words, 16-byte stack alignment at every call site, and execute `vzeroupper` before returning if upper 256-bit vector registers are dirtied.

Resource limits: at most 32 KiB of stack, 16 KiB of `.text`, 16 KiB of read-only data, 0 bytes of writable static data (`.data`/`.bss`), and 128 MiB of additional live mapped space. Only private, anonymous read/write `mmap`, matching `munmap`, and `madvise` on natural mappings of at least 2 MiB are permitted; do not enlarge a mapping merely to qualify for advice. Release every mapping before returning on all normal and error paths. Small sessions that fit within the stack budget should avoid memory system calls; `up_array_stencil` and `up_numeric_edges` perform zero system calls.

All signed 64-bit integer additions, subtractions, and multiplications wrap modulo `2^64` in two's complement (never undefined signed overflow). All floating-point operations use strict IEEE-754 binary64 round-to-nearest-even semantics: fused multiply-add contraction (`FMA`) and floating-point reassociation are strictly forbidden. Every `double` comparison follows exact IEEE-754 `<` polarity, preserving NaN and `-0.0` vs `+0.0` sign bits on the non-taken branch.

Let `mix64(h, x)` denote the unsigned 64-bit fold `(h ^ x) * 0x9e3779b185ebca87ULL + 0x517cc1b727220a95ULL`, and let `dbits(d)` denote the raw `uint64_t` IEEE-754 bit pattern of `double d`.

## 1. Wide optional-field object store (`up_record_store`)

Reject with `UP_BAD_ARGS` (leaving `*out` untouched) if `in == NULL`, `out == NULL`, `count > 262144`, `max_recs == 0`, `max_recs > 65536`, `cells == 0`, `cells > 64`, `rounds == 0`, `rounds > 16`, `(uint64_t)rounds * count > 524288`, or `count > 0 && ops == NULL`.

Each record has 16 independently optional fields: fields `0..7` store `int64_t` and fields `8..15` store `double`. Each field is either **present** (with its exact stored value, including `0`, `-0.0`, or NaN) or **absent**. Records are created sequentially with stable opaque handle IDs `0, 1, ..., live_recs - 1` whose identity never changes as the store grows.

Initialize `*out` to zero. Execute `rounds` independent rounds `r = 0 .. rounds - 1`. At the start of each round, begin with `live_recs = 0` and `cells` detached mutable state cells `(ci = 0, cf = 0.0)`. At the end of each round, fold `live_recs` and every cell's `(uint64_t)ci` and `dbits(cf)` in ascending index order into `out->cell_digest` using `mix64`, then release all round storage before starting the next round so memory usage is independent of `rounds`.

Within each round, process `ops[i]` for `i = 0 .. count - 1`:

- `UP_REC_CREATE (0)`: reject with `UP_BAD_ARGS` if `live_recs >= max_recs` or `field > 0xFFFF`. Allocate handle `id = live_recs++`. For `k = 0..7`, if `(field >> k) & 1`, set field `k` present with `(int64_t)((uint64_t)ival + (uint64_t)k * 17ULL)`, else absent. For `k = 8..15`, if `(field >> k) & 1`, set field `k` present with `fval + (double)(k - 8) * 0.25`, else absent.
- `UP_REC_SET_I64 (1)`: reject with `UP_BAD_ARGS` if `id >= live_recs` or `field > 7`. Set field `field` of record `id` present with `ival`.
- `UP_REC_SET_F64 (2)`: reject with `UP_BAD_ARGS` if `id >= live_recs` or `field < 8 || field > 15`. Set field `field` of record `id` present with exact bit pattern `fval`.
- `UP_REC_CLEAR (3)`: reject with `UP_BAD_ARGS` if `id >= live_recs` or `field > 15`. Mark field `field` of record `id` absent.
- `UP_REC_APPLY (4)`: let `aux_rec = aux & 0xFFFFu` and `c = (aux >> 16) & 63u`. Reject with `UP_BAD_ARGS` if `id >= live_recs`, `aux_rec >= live_recs`, `c >= cells`, or `(aux >> 22) != 0`. If `field >= 4`, release all mappings, set `out->live_recs = live_recs`, `out->completed = i`, and return `UP_BAD_HANDLER`. Otherwise, if `id == aux_rec`, increment `out->alias_hits`, and execute handler `field`:
  - `0`: read field `0` and field `7` of `id` (if a field is absent, increment `out->absent_count` and substitute `0`); update `cell[c].ci = (int64_t)((uint64_t)cell[c].ci + (uint64_t)f0 + (uint64_t)f7)`; write `cell[c].ci` as present to field `1` of `aux_rec`.
  - `1`: read field `8` and field `15` of `id` (if absent, increment `out->absent_count` and substitute `0.0`); compute `t = (f8 * 1.25) + f15` (strict separate ops, no FMA); update `cell[c].cf = cell[c].cf + t`; write `cell[c].cf` as present to field `9` of `aux_rec`.
  - `2`: read field `3` of `id` and field `1` of `aux_rec` (counting each absent field and substituting `0`); compute `v = (int64_t)((uint64_t)a * 3ULL + (uint64_t)b + (uint64_t)cell[c].ci)`; update `cell[c].ci = (int64_t)((uint64_t)cell[c].ci ^ (uint64_t)v)`; write `v` as present to field `4` of `id`.
  - `3`: for `k = 0..15` in ascending order, if field `k` of `id` is present, fold `mix64(present_hash, bits(field[k]) ^ ((uint64_t)k << 56))`, else increment `out->absent_count` and fold `mix64(present_hash, 0xA5A50000ULL | k)`; then fold `(uint64_t)cell[c].ci` and `dbits(cell[c].cf)` into `out->cell_digest`.

On any `UP_BAD_ARGS` or `UP_OOM` mid-stream, release all mappings, set `out->live_recs = live_recs`, `out->completed = i`, and return that status. After all rounds complete, set `out->live_recs = live_recs`, `out->completed = count`, and return `UP_OK`.

## 2. Dynamic sparse key-value map and border query (`up_table_sparse`)

Start with `tables` empty tables (`1 <= tables <= 16`) and `count <= 262144` operations. Reject with `UP_BAD_ARGS` if `in == NULL`, `tables == 0`, `tables > 16`, `count > 262144`, or `count > 0 && (ops == NULL || obs == NULL)`. At `count == 0`, both pointers may be `NULL`.

`UpVal` carries `tag` in `{UP_NIL, UP_I64, UP_F64, UP_BOOL, UP_STR}` and a 64-bit `bits` payload: `UP_NIL` requires `bits == 0`; `UP_BOOL` requires `bits <= 1`; `UP_I64`, `UP_F64`, and `UP_STR` accept any 64-bit payload. For each operation `i = 0 .. count - 1`, validate `target < tables`, `action <= UP_TBL_BORDER`, canonical `key` (for `READ`/`WRITE`), and canonical `value` (for `WRITE`). An ill-formed operation or failed allocation (`UP_OOM`) releases all mappings and stops immediately, leaving `obs[i..count-1]` untouched and preserving `obs[0..i-1]`.

Key normalization before lookup or store: if `key.tag == UP_F64` and its `double` value `x` is finite, integral (`trunc(x) == x`), and satisfies `-0x1p63 <= x && x < 0x1p63`, convert it to `UP_I64` with `(int64_t)x` (`-0.0` becomes `0`). `+0x1p63`, infinities, subnormals, and non-integral floats remain `UP_F64`. Stored values are never modified.

- `UP_TBL_READ (0)`: a nil or NaN key returns `UP_NIL` with `status = UP_OK`. Any other key returns its current stored value or `UP_NIL` if absent, with `status = UP_OK`.
- `UP_TBL_WRITE (1)`: a nil key produces `value = UP_NIL, status = UP_KEY_NIL` with no mutation; a NaN key produces `value = UP_NIL, status = UP_KEY_NAN` with no mutation (even when `op.value` is `UP_NIL`). Otherwise, a non-nil `op.value` inserts or replaces the entry, and a nil `op.value` deletes the entry (a no-op if absent); output is `value = UP_NIL, status = UP_OK`.
- `UP_TBL_BORDER (2)`: query the exact sparse integer border `b` of table `target`, returning `value = { (uint64_t)b, UP_I64 }, status = UP_OK`. Let `S = { k >= 1 : T[k] != nil }` be the set of currently present positive `UP_I64` keys in table `target` (non-positive integers, non-integral floats, booleans, and strings are ignored):
  1. Let `P` be the largest power of two `P = 2^m` (`m >= 3`, so `P >= 8`) such that strictly more than `P / 2` keys of `S` lie in `[1, P - 1]`, or `P = 0` if no such `P` exists.
  2. If `P > 0` and key `P - 1` is absent, binary-search `[lo = 0, hi = P - 1]`: while `hi - lo > 1`, let `mid = (lo + hi) / 2`; if key `mid` is absent set `hi = mid`, else set `lo = mid`; return `lo`.
  3. Otherwise set `i = (P > 0) ? (P - 1) : 0`, `j = i + 1`; while key `j` is present, set `i = j` and `j = 2 * j` (if `j > INT64_MAX / 2`, scan linearly from `i + 1` until absent and return the last present key); then binary-search `[i, j]` (`while (j - i > 1) { mid = i + (j - i) / 2; if (absent(mid)) j = mid; else i = mid; }`) and return `i`.

For example, if only positive integer keys `2..80` are present (with key `1` absent), `P = 128` (`79 > 64`), key `127` is absent, and binary search returns `80`. If only `2..4` are present, `P = 0`, key `1` is absent, and border returns `0`. If `1..80` plus `100000` are present, `P = 128` and border returns `80`.

The session returns `UP_OK` after completing all operations regardless of per-operation `UP_KEY_NIL`/`UP_KEY_NAN` statuses. Storage must remain bounded by peak live entries; delete/reinsert churn over a small live set must not grow memory or perform per-wave mappings.

## 3. Directional-safe numeric array stencil (`up_array_stencil`)

Reject with `UP_BAD_ARGS` (leaving `*out` untouched) if `in == NULL`, `out == NULL`, `pad != 0`, `n > 262144`, `passes == 0`, `passes > 32`, `(uint64_t)passes * n > 2097152`, `mode > UP_ARR_BACKWARD_DIFF`, or `n > 0 && (src == NULL || aux == NULL || dst == NULL)`. Performs zero system calls.

Pointers `src`, `aux`, and `dst` may alias arbitrarily, including `dst == src`, forward overlaps (`src < dst && dst < src + n`), and backward overlaps (`dst < src && src < dst + n`). Implementations must preserve exact element-by-element sequential order within every pass:

- `UP_ARR_STENCIL (0)`: for `p = 0 .. passes - 1`, for ascending `i = 0 .. n - 1`: compute in strict separate IEEE-754 ops (no FMA) `t1 = src[i] * alpha`, `t2 = t1 + aux[i]`, `t3 = t2 * beta`, `v = t3 + gamma`, `v1 = (v < lo) ? lo : v`, `v2 = (hi < v1) ? hi : v1`, and write `dst[i] = v2`. Set `out->ordered_acc = 0.0`.
- `UP_ARR_ORDERED_RED (1)`: initialize `double acc = init_acc`. For `p = 0 .. passes - 1`, for ascending `i = 0 .. n - 1`: compute `t1 = src[i] * alpha`, `t2 = t1 + aux[i]`, `t3 = t2 * beta`, update `acc = acc + t3` in strict ascending order (no reassociation), and write `dst[i] = acc`. Set `out->ordered_acc = acc`.
- `UP_ARR_BACKWARD_DIFF (2)`: for `p = 0 .. passes - 1`, for descending `i = n - 1` down to `0`: compute `t1 = src[i] * alpha`, `t2 = t1 - aux[i]`, `v = (t2 < 0.0) ? -t2 : t2` (strict `< 0.0`, preserving `-0.0` and NaN), and write `dst[i] = v`. Set `out->ordered_acc = 0.0`.

After all passes, compute from final `dst[0..n-1]` raw bit patterns `u_i = dbits(dst[i])`: `out->bit_sum = sum_{i=0}^{n-1} u_i`, `out->bit_xor = xor_{i=0}^{n-1} (u_i ^ ((uint64_t)(i + 1) * 0x9e3779b185ebca87ULL))`, `out->count = (uint64_t)passes * n`, and return `UP_OK`.

## 4. Exact numeric edge and exponentiation kernel (`up_numeric_edges`)

Reject with `UP_BAD_ARGS` (leaving `*out` untouched) if `in == NULL`, `out == NULL`, `n > 65536`, `mode > UP_NUM_INT_EDGES`, or `n > 0` with any required buffer for `mode` being `NULL`: modes `0` and `1` require `xs`, `ys`, `dst_f`; mode `2` requires `xs`, `ia`, `ib`, `dst_f`, `dst_i`. Input and output buffers do not overlap. Performs zero system calls.

Initialize `*out` to zero.

- `UP_NUM_POW_EXACT (0)` and `UP_NUM_POW_FRAC (1)`: for `i = 0 .. n - 1`, compute `r = pow_f64(xs[i], ys[i])` and store `dst_f[i] = r`. Special cases must match IEEE-754 bit-for-bit (any NaN payload is canonicalized to quiet NaN `0x7ff8000000000000ULL` when produced):
  - `pow(x, ±0.0) = +1.0` for any `x` (including NaN and infinities).
  - `pow(+1.0, y) = +1.0` for any `y` (including NaN and infinities).
  - `pow(NaN, y) = NaN` (`y != 0`); `pow(x, NaN) = NaN` (`x != 1.0`).
  - `pow(x, +1.0) = x` for any `x` (preserving `-0.0`, infinities, NaN).
  - `pow(±0.0, y)`: if `y < 0`, `copysign(+inf, x)` when `y` is a finite odd integer, else `+inf`; if `y > 0`, `x` when `y` is a finite odd integer, else `+0.0`.
  - `pow(-1.0, ±inf) = +1.0`.
  - `pow(x, +inf) = (|x| > 1 ? +inf : +0.0)`; `pow(x, -inf) = (|x| > 1 ? +0.0 : +inf)`.
  - `pow(+inf, y) = (y > 0 ? +inf : +0.0)`; `pow(-inf, y) = pow(-0.0, -y)`.
  - `pow(x, y) = NaN` for finite `x < 0` and finite non-integer `y`.
  - `pow(x, +0.5) = sqrt(x)` and `pow(x, -0.5) = 1.0 / sqrt(x)` bit-exact for `x != 0`.
  - Exact integer exponents `y` with `|y| <= 16` where the exact value is representable in binary64 (and overflow/underflow with exact sign for odd/even integer `y`) must be bit-exact.
  - For all other finite `x > 0` and finite non-integer `y`, the result must be within at most `2 ULP` of the exact mathematical real value `x^y` (round-to-nearest-even).
  For `UP_NUM_POW_EXACT`, fold full raw `dbits(r)` (with any NaN canonicalized to `0x7ff8000000000000ULL`) into `out->hash_f` via `mix64`. For `UP_NUM_POW_FRAC`, fold `(dbits(r) + 0x800ULL) & ~0xFFFULL` (or `0x7ff8000000000000ULL` if NaN) into `out->hash_f` via `mix64` (full unmasked `dst_f[i]` is still checked element-by-element to `<= 2 ULP`). Count finite integral outputs in `[-0x1p63, 0x1p63)` into `out->exact_int_count`.
- `UP_NUM_INT_EDGES (2)`: for `i = 0 .. n - 1`:
  1. Let `a = ia[i]`, `b = ib[i]`, `x = xs[i]`. If `b == 0`, stop immediately leaving `dst_f[i..n-1]` and `dst_i[i..n-1]` untouched, set `out->completed = i`, and return `UP_DIV_ZERO`.
  2. Compute signed 64-bit arithmetic shift `sh = sar64(a, b)`: if `b >= 63`, `(a < 0) ? -1 : 0`; if `0 <= b < 63`, `a >> b` (arithmetic); if `b <= -64`, `0`; if `-63 <= b < 0`, `(int64_t)((uint64_t)a << (uint64_t)(-b))`.
  3. Compute `fl = floor(x)` and `ce = ceil(x)` (IEEE-754, preserving `-0.0`, `±inf`, NaN). Write `dst_f[i] = fl + ce` (strict IEEE-754). A rounded value `v` is an exact `int64_t` iff it is finite and `-0x1p63 <= v && v < 0x1p63` (`-0.0` maps to `0`). Count each exact `int64_t` (`fl` and `ce`) into `out->exact_int_count`, and let `fi = fl_exact ? (int64_t)fl : 0`, `ci = ce_exact ? (int64_t)ce : 0`, `tag = (fl_exact ? 1 : 0) | (ce_exact ? 2 : 0)`.
  4. Compute the exact overflow-safe integer loop trip count `trips` for initial value `a`, floating-point limit `x`, and nonzero integer step `b`:
     - If `x` is NaN, `trips = 0`.
     - If `b > 0`: if `x < -0x1p63`, `trips = 0`; else let `lim = (x >= 0x1p63) ? INT64_MAX : (int64_t)floor(x)`; if `a > lim`, `trips = 0`, else `trips = (uint64_t)(lim - a) / (uint64_t)b + 1` (computed without signed overflow via unsigned difference `(uint64_t)lim - (uint64_t)a`).
     - If `b < 0`: if `x >= 0x1p63`, `trips = 0`; else let `lim = (x < -0x1p63) ? INT64_MIN : (int64_t)ceil(x)`; if `a < lim`, `trips = 0`, else `trips = ((uint64_t)a - (uint64_t)lim) / (uint64_t)(0ULL - (uint64_t)b) + 1`.
  5. Combine `res = (int64_t)(((uint64_t)sh ^ ((uint64_t)fi * 3ULL) ^ ((uint64_t)ci * 5ULL) ^ trips) + (uint64_t)tag)`, store `dst_i[i] = res`, fold `(uint64_t)res` into `out->hash_i` and canonical `dbits(dst_f[i])` into `out->hash_f` via `mix64`.

Set `out->completed = n` and return `UP_OK`.

## 5. Composed lifetime session (`up_composed_session`)

Reject with `UP_BAD_ARGS` (leaving `*out` untouched) if `in == NULL`, `out == NULL`, `rounds > 256`, `n > 4096`, `(uint64_t)rounds * n > 262144`, `depth_limit > 256`, `req_depth > 512`, or `fault > 3`.

Initialize `*out` to zero. If `req_depth > depth_limit`, immediately return `UP_DEPTH_LIMIT` with `*out` zeroed and zero mappings performed.

Execute `rounds` rounds `r = 1 .. rounds`, releasing or reusing all round-scoped storage at the end of each round so peak RSS and syscall count stay independent of `rounds`. For each round `r`:

1. **Object store step:** Begin a round-scoped record store of capacity `n` with 4 detached cells `(ci = 0, cf = 0.0)` and round accumulators `present_hash = 0, absent_count = 0, alias_hits = 0, cell_digest = 0`. For `j = 0 .. n - 1`, create record `j` using `UP_REC_CREATE` with `field = (uint32_t)(((uint64_t)seed + (uint64_t)r * 31ULL + (uint64_t)j * 13ULL) & 0xFFFFULL)`, `ival = (int64_t)((uint64_t)seed + (uint64_t)r * 17ULL + (uint64_t)j * 5ULL)`, `fval = (double)((int32_t)(((uint64_t)seed + (uint64_t)r * 11ULL + (uint64_t)j * 3ULL) & 255ULL) - 128) * 0.25`. Then for `j = 0 .. n - 1`, execute `UP_REC_APPLY` with `id = j`, `handler = j & 3u`, `aux_rec = ((j & 3u) == 0) ? j : (j ^ 1u) % n`, `c = (j >> 2) & 3u`. After the loop, fold `(uint64_t)n` and each of the 4 cells' `(uint64_t)ci` and `dbits(cf)` into `cell_digest` via `mix64`, then fold `present_hash ^ cell_digest ^ absent_count ^ alias_hits` into `out->digest_a` via `mix64`.
2. **Sparse map & border step:** Create a round-scoped dynamic table. Let `m = (n < 256) ? n : 256`. Insert positive `UP_I64` keys `k = 2 .. m` with `UP_I64` value `(int64_t)((uint64_t)seed + (uint64_t)r * 17ULL + (uint64_t)k * 5ULL)` (leaving key `1` absent). For `k = 1 .. m / 4`, insert `UP_I64` key `-4099 * (int64_t)k` with `UP_I64` value `(int64_t)(k * 3u)` and `UP_STR` key `k` with `UP_BOOL` value `k & 1u`. Then for every `k` in `[2, m / 2]` with `k % 11 == 0`, delete `UP_I64` key `k` (write `UP_NIL`). Query `b = border(T)` and add `(uint64_t)b` to `out->border_sum`. Fold `(uint64_t)b` into `out->digest_b` via `mix64`, then read `UP_I64` keys `1`, `2`, `(int64_t)m`, and `-4099` in that exact order, folding each returned value's `v.bits ^ (v.tag << 56)` into `out->digest_b` via `mix64`.
   - If `fault == 1`: attempt a write at `UP_NIL` key, release all round storage cleanly, zero `*out`, and return `UP_KEY_NIL`.
   - If `fault == 2`: attempt a write at NaN `UP_F64` key, release all round storage cleanly, zero `*out`, and return `UP_KEY_NAN`.
3. **Directional stencil step:** Populate a round-scoped `double` buffer `buf[0..n-1]` with `buf[j] = (double)((int32_t)(((uint64_t)seed + (uint64_t)r * 29ULL + (uint64_t)j * 7ULL) & 1023ULL) - 512) * 0.125`. If `n >= 2`, run strict ascending non-FMA update `for j = 0 .. n - 2: buf[j + 1] = ((buf[j] * 0.75) + 0.125)`. Compute `double acc = 0.0; for j = 0 .. n - 1: acc = acc + buf[j]` strictly in ascending order, and fold `dbits(acc)` into `out->digest_c` via `mix64`.
4. **Numeric & bounded recursion step:** Let `q = (n < 32) ? n : 32`. For `k = 0 .. q - 1`: if `k % 7 == 6`, let `base = (double)(((k & 3u) + 1u) * ((k & 3u) + 1u))` and `ex = 0.5`; else let `base = (double)((k & 7u) + 1u) * 0.5` and `ex = (double)((int32_t)(k % 7u) - 3)`. Compute `p = pow_f64(base, ex)` and `sh = sar64((int64_t)(((uint64_t)seed + (uint64_t)r * 19ULL + (uint64_t)k) * (uint64_t)(-97LL)), (int64_t)(k % 15u) - 5)`, folding `dbits(p)` then `(uint64_t)sh` into `out->digest_d` via `mix64`. Then compute `rec(req_depth, (uint64_t)seed ^ ((uint64_t)r * 0x9e3779b1ULL))` where `rec(0, s) = s ^ 0x517cc1b727220a95ULL` and `rec(d, s) = mix64(rec(d - 1, s * 6364136223846793005ULL + 1442695040888963407ULL), d)`, folding its result into `out->rec_fold` via `mix64`.
5. **Failure cleanup hook:** If `fault == 3` and `r == 1`, allocate a temporary 256 KiB anonymous mapping (`mmap`) for transient scratch verification; if any `mmap` fails, release all live mappings, zero `*out`, and return `UP_OOM`; otherwise unmap it cleanly before continuing.

Return `UP_OK` after all rounds finish and all mappings are released.

## Scoring

Each region is reported separately across endpoint-inclusive sweeps and mixed regimes covering all five exports. Correctness checks verify exact ABI preservation, stack guard bounds, seccomp syscall policy, null/bad argument handling, exact IEEE-754 special cases and accuracy bounds, alias directions, sparse border semantics, dynamic map edges, flat RSS across churn rounds, and injected `ENOMEM` cleanup. Callable latency, warm/cold whole-process time, peak RSS, linked size, and syscall counts are measured separately.
