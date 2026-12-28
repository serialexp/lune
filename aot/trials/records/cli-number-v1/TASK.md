# Tagged numeric conversion v1

Return one complete GNU `entry.c` (include "number.h") or `entry.S` in a
fenced block and brief correctness and cost notes. No tools or outside material.
Linux SysV AMD64 x86-64-v3 (no AVX-512), Ryzen 9 9900X.
GCC 13.3.0 -O3 -std=gnu17 -march=x86-64-v3 -fno-lto -falign-functions=64 -fno-stack-protector -fno-tree-loop-distribute-patterns.
Export only parse_number. Freestanding, no imports, libc, CRT, allocation,
syscalls, mutable static data, constructors, code generation, input recognition,
evaluator access, undefined behavior or build directives. Source ≤1 MiB,
stack ≤64 KiB, allocated code ≤8192 bytes and all other allocated sections
combined ≤12288 bytes including unwind data. Compile, inspect, link and run
separately in isolation, 512 MiB and 10 CPU seconds per stage. Preserve SysV
nonvolatile registers, stack alignment, direction flag and FP controls
(nearest even, gradual underflow, masked exceptions; sticky flags ignored).

Read only the immutable, arbitrarily aligned span s of length 0..131071
bytes; s may be null for zero length. No terminator or padding guaranteed.
Return {bits,kind}: invalid {0,0}, signed 64-bit integer {two's complement
bits,1}, binary64 {exact IEEE bits,2}. Trim only ASCII 9..13 and 32 at both
ends, then consume one optional + or - followed by the entire numeral.
No internal spaces, underscores, NUL, locale rules or unconsumed suffixes.

* base 2..36: one or more ASCII digits of value below base (0..9, A..Z or
  a..z for 10..35), no special prefixes. Integer, including negation, modulo
  2^64. Letters in range are digits even when they spell words.
* base 0: decimal unless prefixed 0x or 0X, then hexadecimal. One or more
  radix digits, optionally with one point anywhere (including either end).
  Optional exponent: e/E in decimal or p/P in hex, optional sign and one or
  more decimal digits; scales by a power of ten or two respectively. Without
  point or exponent return an integer for hexadecimal (wrap as above) or
  decimal fitting [-2^63,2^63-1]. Otherwise, including decimal integer overflow,
  return binary64 rounded once to nearest, ties to even. Preserve signed zero,
  subnormals and signed overflow to infinity. No inf/nan spellings, 0b or 0o.

No other base is passed. Optimize across lengths, bases, signs, overflow,
exponent and precision sweeps, halfway cases, invalid and seeded mixed inputs.
One warmup then 13 thread CPU samples per batch, plus separate whole processes
with a fixed caller, warm and verified cold CPU, peak RSS, stripped ELF bytes
and syscalls. Each region scored separately. One blind attempt and one fresh
private revision, then separate synthesis.
