# CLI startup v1

Return exactly one complete GNU `entry.c` (include "startup.h") or `entry.S`
in a fenced block, plus brief correctness and cost notes. No tools or outside
material. Linux SysV AMD64 x86-64-v3 (no AVX-512), Ryzen 9 9900X.
GCC 13.3.0 -O3 -std=gnu17 -march=x86-64-v3 -fno-lto -falign-functions=64 -fno-stack-protector -fno-tree-loop-distribute-patterns
Static no-CRT process, entry symbol cli_start. Export only validate_argv and
cli_start; no undefined symbols, libc, allocation, mutable static data,
constructors, code generation, build directives, input recognition, evaluator
access or undefined behavior. Object allocated executable sections <=4096 B,
other allocated sections including unwind data <=4096 B. Separate isolated
compile, inspect, link and run; 512 MiB and 10 CPU seconds per stage.

Implement startup.h. The callable validate_argv makes NO syscalls and retains
no state. Ignore argv[0]. If argc <= 1 return 0 without dereferencing argv
(which may be null). Otherwise argv holds argc immutable pointers; argv[0]
may be null, argv[1..argc-1] point to immutable NUL-terminated byte strings
of arbitrary alignment. No sentinel pointer after the array is guaranteed.
Do not read past NUL or access a later string after detecting an invalid one.
Accept empty strings and validate each argument independently as strict RFC
3629 UTF-8. Accept all encoded Unicode scalar values, including noncharacters.
Reject lone or misplaced continuations, invalid leads C0..C1 and F5..FF,
overlong 2/3/4-byte encodings, UTF-16 surrogates, values above U+10FFFF and
truncation at NUL. No normalization, locale or special option syntax.

All valid: return 0, never call the sink. First invalid: write exactly the
following 56 ASCII bytes (the final escape denotes a single LF, no NUL):
`mahina: error: command-line argument is not valid UTF-8\n`
Use write_err only, fd 2, nonempty contiguous requests. A return 1..len
accepts that prefix; retry the remaining suffix. Retry -4 (EINTR) without
advancing. On zero or any other negative return, stop immediately and return
2. After delivering the full diagnostic return 1. Respect SysV nonvolatile
registers, stack alignment, direction flag and FP controls across callbacks.

cli_start starts at the initial Linux stack, uses its argc and argv, calls
validate_argv with a Linux write syscall sink, then exits by syscall 60 with
the same status. Only write and exit syscalls allowed; no stdout or other
effects. No dynamic loader. Consider both tiny calls and long strings.

Time per complete validation: one warmup then 13 checked thread CPU samples;
separate fresh-process warm and verified cold CPU, peak RSS, stripped image
bytes and syscall counts. Separate regions include no args, empty, ASCII
lengths 0..32768, multibyte and mixed valid strings, 1..256 script args,
invalid classes and positions, seeded mixtures and injected callable sink
faults. The ABI is not limited to those samples. One blind attempt and one
fresh private revision, then separate synthesis.
