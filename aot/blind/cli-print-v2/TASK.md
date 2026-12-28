# CLI print v2

Return only one complete GNU `entry.c` (include "print.h") or `entry.S`
in a fenced block and brief correctness and cost notes. No tools or outside
material. Linux SysV AMD64 x86-64-v3 only (no AVX-512), Ryzen 9 9900X,
GCC 13.3.0 -O3 -std=gnu17 -march=x86-64-v3 -fno-lto -falign-functions=64 -fno-stack-protector -fno-tree-loop-distribute-patterns.
Static no-CRT executable, entry symbol cli_start. Export only cli_start and
run_print; sole external symbol program. No libc, dynamic allocation, mutable
static storage, constructors, code generation, evaluator access, input
recognition, undefined behavior or build directives. Source ≤1 MiB, stack
≤64 KiB, allocated code ≤8192 bytes and all other allocated object sections
combined ≤12288 bytes including unwind data. Caller data excluded. Compile,
inspect, link and execute separately in isolation, 512 MiB and 10 CPU seconds
per stage. Respect SysV nonvolatile registers, stack alignment, direction
flag and FP controls (nearest even, gradual underflow, masked exceptions;
sticky flags ignored). Never read beyond supplied spans or write input.

Implement print.h. One run receives 0..65536 sequential events (8-byte
aligned, immutable), one per evaluated argument or line terminator, plus
an optional terminal diagnostic. A normal stream ends at a line boundary;
a diagnostic may interrupt a line. No initial or trailing tab: before every
argument except the first of a line write one tab, even for empty strings.
Kind 6 writes one LF and resets the argument count (including print()).
Kind 2 emits exactly bits bytes at data, including embedded zeros, without
escaping. Strings include already resolved object text. Kinds 3,4,5 emit
nil,false,true respectively. For kind 7, drain stdout first, then emit the
supplied diagnostic bytes to stderr verbatim, without a tab or newline, and
return 1. No other stderr output. Empty spans may be null, nonempty bytes
have no alignment guarantee. Bytes per span 0..1048576; unused fields ignored.
Normal completion flushes and returns 0. Do not retain state between runs.

Kind 0: signed two's-complement i64 decimal, including INT64_MIN. Kind 1:
all binary64 patterns. Shortest significant digits reading back to the same
binary64 with nearest-even conversion; nearest decimal among shortest, ties
to even. Positional when 1e-7 <= abs(x) < 1e21 (binary64 thresholds), else
one leading digit and lowercase e, mandatory exponent sign, no padding.
No unnecessary point, fractional zeros or leading plus. Exact examples:
1.0 → 1, 1e-7 → 0.0000001, 1e20 → 100000000000000000000, 1e21 → 1e+21,
minimum positive subnormal → 5e-324. Preserve sign on 0, -0, inf, -inf,
nan, -nan (ignore NaN payload). ASCII, locale independent.

run_print performs no syscalls. Use only the supplied write_some callback
on fd 1 and 2. Pass nonempty contiguous bytes; result is 1..len accepted
bytes, -4 EINTR (retry), zero or any other negative result (abort with 2,
no more calls). Retry every unwritten suffix. Buffer stdout (block size
4096, direct larger spans allowed); in line mode (1 vs 0 full) flush on
every end print. With an unrestricted sink, full mode should make no more
than ceil(stdout bytes/4096)+1 stdout calls. No delayed data past return.
cli_start starts at the Linux initial stack, uses program, determines line
mode with ioctl(1,TCGETS,...), writes via Linux write, and exits by syscall
with the same status. Only those syscalls are allowed. No argv parsing.

Report costs per complete stream: one warmup then 13 thread CPU samples
with checked output, plus separate fresh processes measuring warm and
verified cold CPU, peak RSS, actual stripped ELF bytes and syscalls. Each
region separately: signed widths and extrema, exponent and significand
anchors, both signs, subnormals, specials, halfway cases, powers of ten,
variable arity and length, buffering boundaries, recovery, diagnostic,
short-write and EINTR schedules, seeded mixed holdouts. Process tests use
real output descriptors; injected sink faults are callback-only. One blind
attempt and one fresh private revision, followed by a separate synthesis.
