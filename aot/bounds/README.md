# SmallArray: what is actually bounded?

2026-12-23. [Contract](../blind/packet/TASK.md) · [34-instruction comparator](../blind/synthesis.md)

**26 is the exact minimum in the block grammar below, not the x86-64-v3
minimum.** All ten shortest traces lost to the longer comparator. A broader
memory argument gives a weaker bound without assuming that grammar.

## 1. Data movement, independent of block selection

Assume ordinary scalar/SIMD operations with at most one contiguous data
address of at most 32 bytes, disjoint buffers, no out-of-bounds accesses,
no string instructions, implicit bulk work or helpers. Count dynamic
instructions on a valid path, including `ret` but excluding the caller.
Consider arbitrary inputs and initially unrelated destination contents.

* The 40-byte values and 42-byte output each require at least two stores.
  This allows arbitrary overlap and even merging the header with the payload.
  Updating the wire and checksum costs at least one store each. **Six stores.**
* The 39 unchanged payload bytes alone require at least two wire reads, even
  before checking the header. Reading the prior checksum costs another read.
  **Three reads.** These are necessary transfers, not a sufficient algorithm.
* Do not blindly add those counts: read-modify-write instructions can combine
  operations at one address. Four stores to values/out, two addresses on wire,
  one on checksum and `ret` imply **at least eight instructions** even allowing
  such combinations. With separate loads/stores the corresponding floor is ten.
  This is a worst-case bound, not a claim about an input-specific shortcut.

An optimistic Zen 5 resource model allows two stores and four addresses per
cycle ([Hot Chips coverage](https://wccftech.com/amd-zen-5-core-architecture-breakdown-hot-chips-new-chapter-in-high-performance-computing/)).
Charging a store slot per store gives **at least 3 cycles per round** in
steady state, or 3.5 if a normal non-inlined call also consumes one stack
store slot. The block grammar needs seven data stores because the header is
separate: 3.5 cycles, or 4 with that call. These are model floors, not actual
cycle counts. They ignore load-to-use delays, front-end limits, checksum
recurrence, store forwarding, caller work and contention. No fixed frequency
is assumed. LLVM MCA 18 here models Zen 4, not this Zen 5 CPU.

## 2. A finite search with a matching witness

[search.py](search.py) enumerates irredundant covers of ten consecutive words
by 1-, 2-, 4- or 8-word contiguous blocks. Starts are word-aligned relative
to the payload. Overlap is legal because inputs and destinations are distinct
and overlapping stores write identical bytes. Sort by start. Ends must increase
or one block is contained in another. No gaps; a new block must start strictly
after the penultimate exclusive end or the intervening block is redundant.
These rules are sufficient too: every retained block has a private word.
There are 736 covers; a redundant block cannot improve this additive cost.

| Required operations in this grammar | Minimum instructions |
| --- | ---: |
| Update wire (byte, dword, or reconstructed prefix) | 1 |
| Per block: load, shuffle, store values, shuffle, store output, XOR | 6k |
| Combine differences | k−1 |
| Write header, compare header, branch, test differences, branch | 5 |
| Get first native word | 1 |
| Add checksum and reduce (two multiplies or zero-high + divide) | 3 |
| Store checksum, produce success, return | 3 |

Thus `7k + 12`, with `k >= 2`, gives 26. The mask may be a memory operand
or preloaded (+1); `vzeroupper` is optional (+1). The word patch adds two;
rebuilding the eight-byte prefix adds three and is offered only for 8+32.
Reducing the first word before adding the old checksum adds three. The
[generator](witness.py) emits the entire ABI entry, including scalar support
for the other two functions; only `round_trip` is scored here. The comparator
uses a different register schedule and is not a claim about grammar coverage.

The direct reduction extends the synthesis identity to the **whole sum**:
`x <= 4294967295 + 1000000006`. With `B=2^64`, `p=1000000007`,
`M=18446743945`, `M*p-B=417655999` and `x*(M*p-B)<B`. Consequently
`floor(((x*M) mod B)*p/B) = x - floor(x*M/B)*p`, in `[0,p)`. Both
multiplications use the low/high halves specified by the identity. The divide
alternative clears the high dividend and obtains the same remainder.

17,676 traces: 736 × 2 masks × 3 reductions × 2 cleanup choices × 2 patches,
plus 12 reconstructed-prefix variants. Five two-block layouts times two
reductions attain 26. This is an exhaustive **template** search with an
analytic lower bound, not exhaustive instruction synthesis. In particular it
fixes comparison structure, separates the header, and does not search scalar
or mixed transforms, alternative register assignments or all schedules.

## 3. Measurements

Ryzen 9 9900X, CPU 3, unchanged v1 judge and seed. Each row is a separate
16-pair comparison against Claude synthesis, alternating order, 13 samples
per process. Times are median thread CPU ns/round at one million calls. Ratio
is the median of within-pair time ratios, not the ratio of columns.

| 8+32 layout | Instructions | Comparator | Generated | Ratio | Generated faster |
| --- | ---: | ---: | ---: | ---: | ---: |
| Byte update, direct remainder | 26 | 1.191 | 6.415 | 5.380 | 0/16 |
| Byte update, divide | 26 | 1.183 | 6.418 | 5.427 | 0/16 |
| Reconstruct prefix, direct remainder | 29 | 1.190 | 1.576 | 1.314 | 1/16 |
| Reconstruct, reduce first word early | 32 | 1.212 | 1.197 | 0.986 | 11/16 |
| Same 32 instructions, second block of trials | 32 | 1.232 | 1.285 | 1.009 | 7/16 |
| Same with `vzeroupper` | 33 | 1.415 | 1.409 | 1.001 | 8/16 |
| Same with register mask instead of cleanup | 33 | 1.213 | 1.207 | 1.003 | 8/16 |

All ten 26-instruction minima passed the judge and lost **all 160 pairs** at
1M. Their medians ranged from 6.415 to 6.556 ns. The byte store immediately
followed by a wider overlapping load is a plausible explanation; rebuilding
also changes the first-word extraction, so this is not a proof of causality.
The second improvement removes the multiplies from the loop-carried checksum
chain. The 32-instruction result is competitive, not a demonstrated speedup.
The observed gap between instruction count and throughput makes scheduling
and dependency-aware search the next useful extension.

## Reproduce

Run `just trial-bounds` at the worktree root. It enumerates the finite domain,
assembles and counts every minimum using objdump, and checks the real native
witnesses against the sandboxed judge. Requires the [trial tools](../blind/README.md).
No provider request. To emit a fresh file, from `aot/bounds`:

```sh
python3 -B witness.py /tmp/entry.S --patch rebuild --checksum early
```

Omit both switches for the first minimum. `--widths`, `--mask`, `--clean`
and `--checksum divide` cover the alternatives. Run `../blind/paired.py` as
in the operator notes. Raw private reports: `~/Projects/codec-trial-runs/bounds-v1/`
(`short`, `div`, width/reduction pairs, `rebuilt`, `early`, `early-direct`
[repeat], `early-clean-direct` [repeat with cleanup], `register`).
