# Dynamic 3-state boolean sequences: bulk fill, strided sweeps, growth, and round reuse

Implement all four exports declared in `bool_arr.h` for Linux x86-64-v3, System V AMD64 ABI. Submit a single `entry.c` (GNU C17) or `entry.S`. The entry is freestanding, has no CRT, libc, undefined symbols, external dependencies, or writable static state. C flags include `-O3 -std=gnu17 -march=x86-64-v3 -fno-lto -falign-functions=64 -fno-pie -no-pie -ffreestanding -nostdlib -fno-stack-protector -fno-tree-loop-distribute-patterns -ffp-contract=off`. Preserve callee-saved registers, direction flag, floating-point control words, 16-byte stack alignment at every call site, and execute `vzeroupper` before returning if upper 256-bit vector registers are dirtied.

Resource limits: at most 32 KiB of stack, 12 KiB of `.text`, 4 KiB of read-only data (`.rodata`), 0 bytes of writable static data (`.data`/`.bss`), and 128 MiB of additional live mapped space. Only private, anonymous read/write `mmap`, matching `munmap`, and `madvise` on natural mappings of at least 2 MiB are permitted; do not enlarge a mapping merely to qualify for advice. Release every mapping before returning on all normal and error paths. Small sessions that fit within the stack budget (for example, up to 8,192 elements in a single sequence) should avoid memory system calls.

Let `mix64(h, x)` denote the unsigned 64-bit fold `(h ^ x) * 0x9e3779b185ebca87ULL + 0x517cc1b727220a95ULL`.

## Sequence model and exact border definition

A dynamic 3-state boolean sequence maps 1-based positive integer indices `1, 2, ...` to one of three observable states:

- `BA_ABSENT (0)`: no value stored at that index (initial state of every index).
- `BA_FALSE (1)`: boolean false stored at that index (present, distinct from `BA_ABSENT`).
- `BA_TRUE (2)`: boolean true stored at that index (present).

Reading any index `k <= 0` or any index never written (or cleared to `BA_ABSENT`) returns `BA_ABSENT`. Writing `BA_ABSENT` removes the entry at that index (a no-op if already absent).

Let `S = { k >= 1 : seq[k] != BA_ABSENT }` be the set of currently present positive integer indices in a sequence. The exact sequence border `border(S)` is defined deterministically as follows:

1. Let `P` be the largest power of two `P = 2^m` (`m >= 3`, so `P >= 8`) such that strictly more than `P / 2` indices of `S` lie in `[1, P - 1]`, or `P = 0` if no such `P` exists.
2. If `P > 0` and index `P - 1` is `BA_ABSENT`, binary-search `[lo = 0, hi = P - 1]`: while `hi - lo > 1`, let `mid = (lo + hi) / 2`; if index `mid` is `BA_ABSENT` set `hi = mid`, else set `lo = mid`; return `lo`.
3. Otherwise set `i = (P > 0) ? (P - 1) : 0`, `j = i + 1`; while index `j` is present (`!= BA_ABSENT`), set `i = j` and `j = 2 * j`; then binary-search `[i, j]`: while `j - i > 1`, let `mid = i + (j - i) / 2`; if index `mid` is `BA_ABSENT` set `j = mid`, else set `i = mid`; return `i`.

Examples:
- Empty sequence: `P = 0`, index `1` absent, `border = 0`.
- Contiguous `1..N` present (whether `BA_FALSE` or `BA_TRUE`): `border = N`.
- Present indices `2..80` with index `1` absent: `P = 128` (`79 > 64`), index `127` absent, binary search returns `80`.
- Present indices `2..4` with index `1` absent: `P = 0`, index `1` absent, `border = 0`.
- Present indices `1..80` plus `100000`: `P = 128` (`80 > 64`), index `127` absent, `border = 80`.

## 1. Bulk contiguous fill and query (`ba_bulk_fill`)

Reject with `BA_BAD_ARGS` (leaving `*out` untouched) if `in == NULL`, `out == NULL`, `n > 2000000`, `fill_count > 32`, `patch_count > 1024`, `query_count > 65536`, `(fill_count > 0 && fills == NULL)`, `(patch_count > 0 && patches == NULL)`, or `(query_count > 0 && queries == NULL)`.

Validate every fill command `fills[0..fill_count-1]` and patch `patches[0..patch_count-1]` before mutating `*out` (or release all mappings and leave `*out` untouched on `BA_BAD_ARGS` / `BA_OOM`):
- Each `BaFillCmd` requires `pad == 0`, `val <= BA_TRUE`, `stop <= n`, and if `start <= stop` then `start >= 1` (`start > stop` is a valid empty range that performs 0 writes).
- Total fill writes across all fill commands must satisfy `sum(start <= stop ? (uint64_t)(stop - start + 1) : 0) <= 4000000`.
- Each `BaPatch` requires `pad == 0`, `val <= BA_TRUE`, and `1 <= index && index <= (int64_t)n`.

Execute on a fresh empty sequence scoped to this call:
1. For `f = 0 .. fill_count - 1`, if `fills[f].start <= fills[f].stop`, assign `seq[idx] = fills[f].val` for every `idx` in `[fills[f].start, fills[f].stop]`, adding `stop - start + 1` to `writes`.
2. For `p = 0 .. patch_count - 1`, assign `seq[patches[p].index] = patches[p].val`, incrementing `writes` by `1`.
3. Compute `true_count` (count of `idx` in `[1, n]` with `seq[idx] == BA_TRUE`), `false_count` (count of `idx` in `[1, n]` with `seq[idx] == BA_FALSE`), `border = border(S)`, and `query_digest`: starting from `h = 0`, for `q = 0 .. query_count - 1`, read `s = state(queries[q])` (`BA_ABSENT` if `queries[q] <= 0 || queries[q] > (int64_t)n`) and set `h = mix64(h, (uint64_t)s)`.

Release all mappings before returning. Store `border`, `true_count`, `false_count`, `query_digest`, and `writes` into `*out`, and return `BA_OK`. If an allocation fails, release all mappings, leave `*out` untouched, and return `BA_OOM`.

## 2. Strided overwrite sweeps (`ba_strided_sweep`)

Reject with `BA_BAD_ARGS` (leaving `*out` untouched) if `in == NULL`, `out == NULL`, `n > 1048576`, `sweep_count > 256`, `query_count > 65536`, `init_val > BA_TRUE`, `(sweep_count > 0 && sweeps == NULL)`, or `(query_count > 0 && queries == NULL)`.

Validate every sweep `sweeps[0..sweep_count-1]`: each requires `pad == 0`, `val <= BA_TRUE`, `step >= 1`, `stop <= n`, `cond_idx <= n`, and if `start <= stop` then `start >= 1` (`start > stop` is a valid empty sweep).

Execute on a fresh empty sequence scoped to this call:
1. Initialize `writes = 0`. If `n > 0` and `init_val != BA_ABSENT`, assign `seq[idx] = init_val` for `idx = 1 .. n` and add `n` to `writes`.
2. For `s = 0 .. sweep_count - 1`:
   - If `sweeps[s].cond_idx != 0` and `seq[sweeps[s].cond_idx] != BA_TRUE`, skip this sweep.
   - Otherwise, if `sweeps[s].start <= sweeps[s].stop`, iterate `uint64_t idx = sweeps[s].start; idx <= sweeps[s].stop; idx += sweeps[s].step`, assigning `seq[idx] = sweeps[s].val` and incrementing `writes` by `1`.
3. Compute `true_count`, `false_count`, `border = border(S)`, and `spot_digest`: starting from `h = 0`, for `q = 0 .. query_count - 1`, read `s = state(queries[q])` (`BA_ABSENT` if `queries[q] <= 0 || queries[q] > (int64_t)n`) and set `h = mix64(h, (uint64_t)s)`.

Release all mappings before returning. Store `border`, `true_count`, `false_count`, `spot_digest`, and `writes` into `*out`, and return `BA_OK`. On `BA_BAD_ARGS` or `BA_OOM`, release all mappings and leave `*out` untouched.

## 3. Dynamic growth, holes, and border stream (`ba_dynamic_ops`)

Start with `seqs` (`1 <= seqs <= 16`) empty sequences and `count` (`0 <= count <= 262144`) operations. Reject with `BA_BAD_ARGS` if `in == NULL`, `seqs == 0`, `seqs > 16`, `count > 262144`, or `(count > 0 && (ops == NULL || obs == NULL))`. At `count == 0`, `ops` and `obs` may be `NULL`.

Process `ops[i]` sequentially for `i = 0 .. count - 1`:
- Validate `target < seqs`, `action <= BA_OP_BORDER`, and `pad == 0`.
- For `BA_OP_READ (0)`: require `val == 0`. Read `seq[target][index]` (returning `BA_ABSENT` for any `index <= 0` or unwritten index). Write `obs[i] = { value = state, status = BA_OK, pad = 0 }`.
- For `BA_OP_WRITE (1)`: require `val <= BA_TRUE` and `1 <= index && index <= 2000000`. Set `seq[target][index] = val` (growing capacity on demand, including sparse jumps beyond current capacity, hole creation with `BA_ABSENT`, and hole refill). Write `obs[i] = { value = 0, status = BA_OK, pad = 0 }`.
- For `BA_OP_BORDER (2)`: require `val == 0`. Query `b = border(seq[target])`. Write `obs[i] = { value = b, status = BA_OK, pad = 0 }`.

If operation `i` is invalid (`BA_BAD_ARGS`) or an allocation fails (`BA_OOM`), release all mappings and return immediately, leaving `obs[i..count-1]` untouched and preserving `obs[0..i-1]`. After all `count` operations complete, release all mappings and return `BA_OK`.

## 4. Multi-round scoped churn and reuse (`ba_round_churn`)

Reject with `BA_BAD_ARGS` (leaving `*out` untouched) if `in == NULL`, `out == NULL`, `pad != 0`, `(flags & ~7u) != 0`, `rounds > 2048`, `max_n > 262144`, `strides == 0`, `strides > 16`, or `(uint64_t)rounds * max_n > 4194304`.

Initialize `*out` to zero. If `rounds == 0` or `max_n == 0`, return `BA_OK` with `*out` zeroed and zero mappings performed.

Execute `rounds` independent rounds `r = 1 .. rounds`, reusing or releasing round-scoped storage across rounds so steady-state memory usage and `mmap`/`munmap` syscall count remain bounded and independent of `rounds`. For each round `r`:

1. Determine round length `n_r`:
   - If `(flags & BA_CHURN_VARY_SIZE) == 0` or `max_n < 4`: `n_r = max_n`.
   - Otherwise: let `lo = max_n / 4`, `span = max_n - lo + 1`, and `n_r = lo + (uint32_t)(((uint64_t)r * 997ULL + (uint64_t)seed) % (uint64_t)span)`.
2. Begin with a fresh round-scoped sequence of length `n_r` filled at indices `1 .. n_r` with `init_r = (((r ^ seed) & 1u) != 0) ? BA_TRUE : BA_FALSE`.
3. For `k = 1 .. strides`: let `step = k + 1`, `start = ((k & 1u) != 0) ? step : step * 2u`, and `v = ((k & 1u) != 0) ? BA_FALSE : BA_TRUE`. For `uint64_t idx = start; idx <= n_r; idx += step`, assign `seq[idx] = v`.
4. If `(flags & BA_CHURN_CLEAR_HOLES) != 0` and `n_r >= 8`: let `drop = (r % 5u) + 1u` (`1..5`); clear indices `n_r - drop + 1 .. n_r` to `BA_ABSENT`.
5. Compute `b = border(S)`, `t_cnt` (count of `BA_TRUE` in `1..n_r`), `f_cnt` (count of `BA_FALSE` in `1..n_r`), and spot states `s1 = state(1)`, `s2 = state(n_r / 2)` (`BA_ABSENT` if `n_r / 2 == 0`), `s3 = state(n_r - 1)` (`BA_ABSENT` if `n_r <= 1`), `s4 = state(n_r)`.
6. Fold `b`, `t_cnt`, `f_cnt`, and `(s1 | (s2 << 2) | (s3 << 4) | (s4 << 6))` in that order into `out->digest` via `mix64`. Add `b` to `out->border_sum`, `t_cnt` to `out->true_sum`, `f_cnt` to `out->false_sum`, and increment `out->completed_rounds`.
7. If `(flags & BA_CHURN_OOM_PROBE) != 0` and `r == 1`: acquire a transient 256 KiB anonymous `mmap` mapping; if it fails, release all live mappings, zero `*out`, and return `BA_OOM`; otherwise unmap it cleanly before proceeding.

If any allocation fails during the session, release all live mappings, zero `*out`, and return `BA_OOM`. After all `rounds` finish, release all live mappings and return `BA_OK`.

## Scoring

Each region is reported separately across endpoint-inclusive sweeps and mixed regimes covering all four exports. Correctness checks verify exact ABI preservation, stack guard bounds, seccomp syscall policy, null/bad argument handling, exact 3-state semantics, strided sweeps, sparse jumps, hole creation/refill, exact border results, flat RSS and constant mapping counts across churn rounds, and injected `ENOMEM` cleanup. Callable latency, warm/cold whole-process time, peak RSS, linked size, and syscall counts are measured separately.
