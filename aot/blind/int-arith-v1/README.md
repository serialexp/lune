# Tagged arithmetic — Gate 1, local controls only

Only `TASK.md` and `arith.h` are the question. No freeze or provider access.
The reference is a SysV function, **not** a whole-program compiler or a claim
that existing arithmetic leaves are admitted. The unchanged interest example
(`aot/whole/examples/interest.mah`) motivates keeping multiply and add separate:
tier zero with 0 and 1 days prints 550 and 550.03055. Its loop is not part of
this scalar contract.

## Observable boundaries

Inputs are register-only. The 16-byte result returns bits in RAX and kind/status
in EDX/high RDX. The judge calls the production `arith` functions, including
`fmath.fmodRuntime`, and `stdlib_math.floorOf` on numeric inputs. It compares
all three fields, not decimal strings or an ULP tolerance. Non-numbers are one
class; the process uses nil from failed conversion. The judge crosses all eight
operations with all nine tag pairs and 23×23 fixed bit patterns, plus 16384
seeded pairs of random payloads and numeric tags. A separate untimed ABI thunk
checks preserved registers, DF and empty x87 tags; FP controls checked after
each probe and timed batch. A gap of one bit in a subnormal, register damage,
wrong status, and a signal are all failures. Isolation does not replace manual
review of source and disassembly before any new entry is judged.

Integer division guards 0 and −1 before IDIV and adjusts nonzero remainders
when signs differ. Float conversion and arithmetic use scalar v3 instructions;
FLOOR disambiguates CVTTSD2SI's indefinite result from exact −2^63. MOD uses
FPREM (repeat on C2, then pop both registers) and one binary64 sign correction.
Signed zero bypasses correction. NaNs and invalid inputs use the specified
multiply/divide, not x87 NaN selection. The reference uses 16 red-zone bytes,
no heap, imports or auxiliary table. Test split rounding with
(1 + 2^-27) × (1 − 2^-27) − 1: separate result +0, fused result −2^-54.
GCC contraction disabled and checked with a C object disassembly control.

## Region plan (zero-based, no pooling)

* 0–9: 1 + floor(255 i / 9) dependent integer multiplies. 10–17: one call
  per opcode. 18–42: 256-operation integer wraps, signed division/modulo,
  float and mixed operations, zeros, subnormals, infinities and floor edges.
* 43–44: split rounding and floor of computed NaN. 45–48: print a value
  first, then fail on line 7 with integer // or % by zero, nil + 1, or
  floor(nil). The ordinary diagnostic ends in `at program.lua:7`; the bad
  argument starts with `program.lua:7:` after the runtime prefix. Compare
  both byte streams and status 1. No argument or result appears in the
  linked operation triples. Only the fixed caller knows the program layout.
* 49–51: three seeded opcode streams resetting the dependency every fourth
  step. 52–61: float remainder exponent gaps floor(2097 i / 9) against both
  signs of the minimum subnormal. 62–71: both signs of powers of two with
  shifts floor(62 i / 9) for integer quotient and remainder. 72–81: floor of
  both signs at exponents −1074 + floor(2097 i / 9). All are 256 calls.

One warmup, 13 thread CPU samples per batch; store results inside timing,
check afterward. The trusted judge exports three runtime argument strings
and operation triples to `scripts.mah`. All process arms receive identical
argv. The Linux caller validates argv and parses those strings via the startup
and number controls, invokes arithmetic and renders each result through the
print control. Scripts assign and print each result in order. Script emission
and caller event storage are linear in count, bounded at 256 steps, 512 events;
FPREM work is bounded by the binary64 exponent range. Three rotated cold/warm
pairs per engine under Bubblewrap, wait4 user+system ns, verified file eviction,
maximum RSS bytes, stripped ELF bytes and separate strace -c including execve.
CPU affinity is not isolation. A clean previous UnsupportedOperation with no
image is a refusal, not a timing or parity pass. No host fallback.

## Reproduction

From the repository with `ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local` and the
sibling `int-arith-v1-trial-runs` directory, use `just trial-tools`,
`just trial-judge-test`, then `./zig-out/bin/mahina` on:

```
aot/blind/test_int_arith.mah
aot/blind/int-arith-v1/process.mah 3 [path-to-saved-seed]
aot/blind/int-arith-v1/report.mah <printed-directory> <fresh-regions.tsv>
```

`process.mah` pins the f866d193 ReleaseFast VM and 01d1cd90 Safe compiler by
SHA-256. The initial local.rAWY45vl exploratory run had 60 regimes; do not
compare it as a complete trial. The 82-region local.6w61DMcN run uses the
expanded sweeps and register/stack checks. It matched all 82, with no JIT
median loss. Previous matched 14 and refused 68. Callable text 493 bytes,
zero other allocated bytes. Linked control 15616–16384 bytes including 4248
text and 10723–11488 rodata. No claims about compiler transfer or optimality.
