# CLI print v2 — private revisions

After `001218a7`, one fresh request per original route. Verified original
prompt prefix, own pinned C, listing and 73-region callable feedback only.
No outside-context indicators. All three unchanged C entries accepted after
review and isolated checks. Three syscall sites, aligned frames below 5 KiB
plus caller, no external runtime, no writable static sections or AVX-512.
Same CPU 3, seed, sampling and rotation as first round. All 73 native process
regions matched tier zero for each entrant, zero warm or cold JIT losses.

| Revision | code B | rodata B | mixed ELF B | warm/cold µs | callable ns | vs first | vs assembly |
|---|---:|---:|---:|---:|---:|---|---|
| Claude |4322|10208|23592|152/237|3747|63/2/8|68/5/0|
| Codex |6162|5025|20296|147/321|3467|61/4/8|72/0/1|
| Neon |6417|10160|25616|188/247|3497|48/15/10|67/4/2|

Mixed peak 196608 B, four syscalls each. Pair counts = faster in both orders /
slower in both / inconclusive, 16 back-to-back AB/BA pairs per comparator.
Tables give each region separately, delta = revision minus baseline in ns
per stream; sibling activity fraction is recorded, not isolated. Mixed paired
deltas vs first: −1887.5 / −3211 / −536.5 ns respectively. Order-matched
results differ from unpaired medians: use the pairs for revision effects.
No complete-domain win.

- Claude uses packed vector digit generation, an ambiguity fallback to the
  first interval calculation, and fixed-size copies into owned slack.
- Codex uses 40 immutable binary128 anchors, a bounded integer fallback and
  three-digit groups. Enumerated anchor shifts 25..63. Speculative four-byte
  stores remain inside padded local output.
- Neon trades its factored table for a direct table, uses explicit one-byte
  alignment on vector aliases and moves specials into the dispatch loop.
  Short copy guarded by positive length; wide tails stay in owned slack.

Multiple simultaneous changes; no single-cause inference from these pairs.
