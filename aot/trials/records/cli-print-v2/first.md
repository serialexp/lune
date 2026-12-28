# CLI print v2 — independent first submissions

Freeze `e5d53281`. Three single requests, no retries. Every prompt ended in the
exact frozen packet; Neon had the standard text-only prefix, `--no-server`,
masked rules and empty project/skills/plugin mounts. No outside-context signals
in any returned answer. Claude reported `claude-opus-5-6`; Codex and Neon did
not report model IDs; requested routes recorded separately. Exact fenced C
only. No repairs, no v1 entries. Operator controls excluded from submissions.

Each entry passed manual review, isolated compilation, object inspection,
five callable processes (one warmup, 13 samples each) and native replay.
First sample as each source cleared review; remaining four rotated with the
operator. All use CPU 3, one private seed, original 73 modes and GCC profile.
All native process outputs/status matched tier zero; no median process JIT
losses, warm or cold. Replay of the control reproduced all 219 source,
descriptor and executable hashes. See `*-regions.tsv` for medians, full
ranges and process spreads. No domain-wide winner inferred.

| Entry | executable B | rodata B | mixed ELF B | warm/cold µs | callable ns/stream |
|---|---:|---:|---:|---:|---:|
| Assembly |1520|10096|19952|196/241|4789|
| Claude |5154|10064|24168|130/224|3586|
| Codex |6162|409|15928|152/194|5991|
| Neon |7441|1080|17496|97/259|3006|

Mixed: 196608 B peak RSS and four syscalls each. Object rodata includes
constant sections but not notes/unwind or caller data. All use write and
TCGETS with a process-termination syscall (`exit` or `exit_group` in these
single-threaded images); no callable syscall. No mutable static state or
unsupported imports. The GNU assembler data declarations generate constant
bytes, not toolchain options. No FP-control changes or AVX-512 seen.

- Claude: 617 normalized powers computed by assembler arithmetic, packed
  groups of eight decimal digits and 128 B writable slack. Byte copies via
  builtins, no over-aligned input casts. Aligned frame and complete-block
  direct writes; short writes retain the suffix.
- Codex: stack-local cache indexed −292..324, built outwards as needed;
  exact fallback compares integer limbs near a rounding boundary. Main frame
  0x36f8 plus small helpers, below stack cap. Buffered tail guarded by 32 B.
- Neon: 24 coarse 192-bit powers and 27 fine factors, one center product
  plus shifted deltas. GNU alias types explicitly aligned to one byte, copy
  lengths guarded, 64 B output slack. Reconstructing factors trades work for
  fewer constant bytes; timings alone do not isolate that effect.

All three include signed extrema, arbitrary binary64 and retry paths. Passing
these inputs does not prove correctness on every bit pattern. Timings from
other entries, comparative ranks and private data are not revision feedback.
