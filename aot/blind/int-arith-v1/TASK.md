# Tagged arithmetic v1

Return one complete GNU `entry.c` (include "arith.h") or `entry.S` in a
fenced block with brief correctness and cost notes. No tools or outside material.
Linux SysV AMD64 x86-64-v3 (no AVX-512), Ryzen 9 9900X.
GCC 13.3.0 -O3 -std=gnu17 -march=x86-64-v3 -fno-lto -falign-functions=64 -fno-stack-protector -fno-tree-loop-distribute-patterns -ffp-contract=off.
Export only arithmetic. Freestanding; no imports, libc, CRT, allocation,
syscalls, mutable static data, constructors, code generation, input recognition,
caller access, undefined behavior or build directives. Source ≤1 MiB, stack
≤64 KiB, allocated code ≤8192 bytes and all other allocated sections combined
≤12288 bytes including unwind data. Compile, inspect, link and run separately
in isolation, 512 MiB and 10 CPU seconds per stage. Preserve SysV nonvolatile
registers, stack alignment, direction flag and FP controls (nearest even,
gradual underflow, masked exceptions; sticky flags ignored). Empty x87 stack
on entry and return. No contraction, fast math or reassociation.

One call performs one operation. Inputs have status zero and kind 0 (not a
number, bits ignored), 1 (two's-complement int64) or 2 (binary64 bits).
Only listed operations are passed. NEG and FLOOR ignore y entirely. A required
non-number returns {0,0,TYPE_ERROR}, except FLOOR returns {0,0,BAD_ARGUMENT}.
Check types before zero. Success has status zero and the exact kind and bits.

* ADD, SUB, MUL, NEG on integers wrap modulo 2^64 with integer result.
  Floating NEG flips only the sign bit. DIV always returns binary64.
* For two integers, FLOOR_DIV and MOD return integers: floor quotient and
  corresponding remainder (zero or sign of y). Zero divisor returns
  {0,0,ZERO_DIVISOR}. INT64_MIN with −1 gives INT64_MIN and 0 respectively.
* All other binary cases promote integers by correctly rounded conversion
  and return binary64. ADD, SUB, MUL, DIV are strict IEEE operations.
  FLOOR_DIV rounds DIV down to integral binary64. MOD first computes exact
  truncating fmod with sign of x (including signed zero); if m and y have
  strictly opposite signs add y once to m. Finite x modulo infinite y starts
  with m=x. Floating zero divisors are not errors.
* FLOOR leaves integers unchanged. For binary64 round down; return integer
  if the result is in [-2^63,2^63), including both zeroes as integer 0;
  otherwise return the rounded binary64.
* All bit patterns are in scope. Use x86 scalar IEEE invalid result
  0xfff8000000000000 for invalid operations without a NaN input. For float
  MOD with zero divisor, infinite dividend or NaN use (x*y)/(x*y). Preserve
  and quiet input NaNs (left operand takes priority when both are NaNs),
  except NEG as above. FLOOR preserves signed infinity.

Scoring includes dependent and independent batches of 1..256 calls, mixed
kinds, extremes, exceptional cases, exponent gaps and seeded holdouts. One
warmup then 13 thread CPU samples per batch. Separate matched processes
include input conversion, result formatting and diagnostics, warm and verified
cold cache, peak RSS, stripped ELF size and syscalls. Each region is reported
separately. One blind attempt and one fresh private revision, then synthesis.
