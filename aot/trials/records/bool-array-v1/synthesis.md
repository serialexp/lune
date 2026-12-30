# Gate 4 Separate Synthesis — `bool-array-v1`

- **Provider / Model:** `claude` (`claude-opus-5-6`, CLI `2.1.354`, requested `default`)
- **Session:** `8d4462bd-48e5-4447-b38b-cd6be29c5342` (`2026-12-30T20:46:45Z`, 6m 01s, exit 0)
- **Paid request ledger:** request **5 / 5** (`claude-r1`, `agy-r1`, `claude-r2`, `agy-r2`, `synthesis`; 0 retries, 0 Grok, `codex` unavailable)
- **Input manifest:** numbered accepted baselines (`Entry 1`: `agy-r1/entry.c` `972e44f1…`, `Entry 2`: `claude-r2/entry.c` `16cd4bea…`) with timings, sources, disassemblies, and original contract (`TASK.md` `1989049f…`, `bool_arr.h` `a147c1d1…`), zero provider names, zero rankings, zero seed/judge.
- **Verbatim output:** `aot/trials/records/bool-array-v1/synthesis.txt` (`34,964 B`)
- **Extracted `entry.c` SHA-256:** `956882356d4137d6550f6cca10a49d7bb039f06099ded3c7734329fa07592dc9` (`32,835 B`)

## Gate Verdict: REJECTED (`resource` — object `.text` budget)

Compiled cleanly under the exact freestanding x86-64-v3 flags (`0` warnings, `0` undefined symbols, `0 B` `.data`/`.bss`, `96 B` `.rodata.cst32`), but exceeded the `12,288 B` `.text` resource limit:

- **`.text`:** `16,767 B > 12,288 B` (rejected on object budget without CPU-3 scoring; no retry performed).

## Architectural Triage (Rule Z-6 Filtering)

### Rejected Packet-Specific Shortcuts (NOT admitted into `general/entry.c` or compiler)
1. **Shared uniform 256-element block directory (`ba_bulk_fill`)** — inherited from Entry 2 (`claude-r2`); exploits the packet's explicit `fill_count <= 32` range list rather than lowering general loops.
2. **Backward sweep condition scan + unmaterialized L1 tile streaming (`ba_strided_sweep`)** — skips materializing the array when `query_count <= 2048` by resolving `cond_idx` backwards through earlier sweep descriptors; cannot generalize to arbitrary imperative programs with mid-loop reads or aliasing. Also noted by the author to omit `mmap` on large strided sessions with few queries (changing `ENOMEM` behavior).
3. **Single shared round-invariant churn template + adaptive prefix rank table (`ba_round_churn`)** — inherited from Entry 2 (`claude-r2`); skips physical per-round fill and strided sweeps by exploiting the packet's fixed stride progression.

### Admitted 100%-General Techniques Extracted Into `general/entry.c` & Verified by Controlled Swaps
1. **Branchless AVX2 `vpsllvq` + `vpminud` periodic bitmask strided sweep (`2 <= step <= 64`)** — computes per-lane 64-bit shift offsets `[o0, o1, o2, o3]`, generates 256-bit strided write masks in a single `vpsllvq` instruction, and advances all 4 lane phases modulo `step` via `vpminud(o - sub, o + add)`. Covers ALL strides `2..64` in one compact loop (`1,179 B` `.text`), applies identically to both packed 2-bit (128 elems/vec) and 1-bit dense (256 elems/vec) arrays, and proved `5.44x–35.58x` faster than scalar strided writes in `swap-scalar-stride`.
2. **64-bit modulo-64 probe-filter border cache (`seen_mask` + `dirty` bits)** — records `seen_mask |= 1ULL << (k & 63)` for every index probed during `border(S)`, so subsequent writes that neither change `P` nor touch any bit in `seen_mask` return the cached `#t` in O(1) without touching the array. Proven sound across 10,000 adversarial mutations in `aot/bounds/bool-array-v1/search.zig`.
3. **O(1) full-density border skip (`present_count == n => border = n`)** — avoids binary search whenever a fused bulk/strided tally observes all `n` indices present.
