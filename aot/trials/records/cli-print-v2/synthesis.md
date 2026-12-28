# CLI print v2 — separate synthesis

After `4bf146cd`, one fresh Claude default request (`claude-opus-5-6`).
Six distinct numbered accepted C sources, own disassemblies and callable
summaries, no operator control, provider names, ranks, seed or judge. No
outside-context indicators. Unchanged GNU C used a direct table, packed
vector digit generation for large numbers, small integer pair lookup,
interval fallback and output staging with 96 B slack. Object audit: 5203 B
text, 10384 B rodata including constants, 10880 B allocated non-code, no
mutable globals, runtime imports or AVX-512; three syscall sites in process
helpers, main frame 0x1088 plus saves. Wide aliases use alignment one.

All 73 regions matched tier zero; no warm/cold JIT losses. Same CPU 3 and
seed. Five callable process medians, mixed 3566 ns/stream, all-float 5250.
Mixed executable 24656 B including events, 196608 B peak RSS, four syscalls,
136/244 µs warm/cold. See `synthesis-regions.tsv` for ranges and other modes.

16 alternating pairs per comparator. Counts below are faster in both orders,
slower in both, and split/tied. Tables use synthesis minus comparator and
include sibling activity. No global winner: the synthesis loses in both
orders on 44 regions against the Neon revision.

| Comparator | faster | slower | split/tied |
|---|---:|---:|---:|
| Claude R1 |67|4|2|
| Claude R2 |39|6|28|
| Codex R1 |67|0|6|
| Codex R2 |32|18|23|
| Neon R1 |51|14|8|
| Neon R2 |11|44|18|
| Assembly |68|3|2|
