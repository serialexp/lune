# Dense loop v1 — independent submissions

Freeze `ff442348` (parent `2a562672`). Three fresh text-only requests via
`just trial-{claude,codex,agy} dense-loop-v1`. Each received the same 4,677
bytes of TASK.md and dense.h with file labels; the existing Antigravity
profile prefixes a text-only response instruction. No tool traffic accepted.
Only returned metadata is reported, not a guess based on the CLI default.
Raw prompts, run metadata, answers and scores: `../dense-loop-v1-trial-runs/`
under `<route>-r1/` (private). Each failed attempt consumes its lane.

- Claude Code 2.1.354: rejected on contract review. The C code casts `p`
  and `p + cnt - 4` to `__m256i *` before passing them to the unaligned
  intrinsic. The public span only promises 8-byte alignment. GNU17's pointer
  conversion requires alignment for the destination type; GCC 13's AVX header
  declares the 32-byte vector and the alignment-1 `__m256i_u` separately.
  For example, count 5 on an aligned base already makes the second address
  misaligned. An unaligned machine store does not fix the source conversion.
  No repair, compilation or timing. Only the generic contract category is fed back.
- Codex CLI 0.172.0: default, model unreported, one recognized pre-turn
  warning. The unsigned order transform reflects descending indices and
  uses a capped distance quotient (128-bit product before division). The
  binary64 path corrects integer limits outward only on the excluded side,
  detects stalls, and skips same-binade runs after a real addition fixes tie
  parity; it excludes the negative power-of-two edge. Linear passes become
  two affine runs with additive corrections at origin and sign change. These
  corrections superpose even when closer than four cells. Short prefixes
  are scalar; unaligned vector accesses use `__m256i_u`. Magnitudes below
  3.2M per cell and 2.1e11 for the sum leave ample signed range. The emitted
  object has 5,352 text bytes, 936 bytes of read-only constants, no writable
  data or imports; AVX2 four-store blocks, bounded tails, no dynamic scratch.- Antigravity 1.6.4: requested gemini-4-neon-high, model unreported.
  Rejected under the same pointer-conversion rule. With first=1, limit=n=5,
  step=1 and passes=1, the initial boundary consumes one cell and the next
  four go to the short-span unaligned intrinsic via `(__m256i *)dst` at
  cells+1. Even a 32-byte aligned cells base fails that conversion. No
  repair, compilation or timing. Only the generic contract category is fed back.

## Measurement and reading the tables

Public `<lane>-regions.tsv` records all 129 modes separately. CPU 3, same
private seed as the freeze. `just trial-score` ×5 (isolated GCC 13.3.0, v3,
static link, judge object `fef6613ecd07490f3a90c8f9155c3653e9b7eb0889ccc4bddb477415389ddf25`).
For each process take the median of 13 timed batches divided by 16; report
median and extrema of those five medians in ns/call. Process columns measure
fresh **16-call** runs including input, weighted digest and decimal output:
three verified cold/warm repetitions, median and max-minus-min in ns, peak
RSS in bytes, stripped ELF bytes and completed syscall count including exec.
Native-only replay (`64791668`) uses the unchanged standalone adapter, checks
the score's source, flags, packet, object listing and judge before linking,
and runs inside the open corpus namespace with the packet resource limits.
The operator assembly is not a blind entrant. The frozen `regions.tsv`
retains the original one-process callable and rotated VM comparisons;
`own-regions.tsv` is the independent repeated callable and native-only replay
with the same ELF hash. No pooled speed ranking or compiler evidence.
Codex vs the repeated operator run, lower/equal/higher over 129 modes:
warm CPU 127/0/2, cold 120/2/7, RSS 75/54/0, ELF 0/0/129, syscalls
0/129/0. Both had lower warm and cold medians than the frozen JIT throughout.
At n=65536 Codex measured 24829.6875 ns/call, 388000/429000 ns per process,
393216 peak bytes and 7760 ELF bytes. The reference measured 66510.8125
ns/call; its isolated process replay was 1730000/2037000 ns vs the frozen
1301000/1434000. Process blocks are not paired; replay spread matters at
small sizes. Do not attribute every difference to the algorithm.
