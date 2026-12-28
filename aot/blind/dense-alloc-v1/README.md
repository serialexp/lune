# Dense contiguous storage — local Gate 1 only

No invitations or admission. The question is **TASK.md and alloc.h only**.
`dense-loop-v1` supplied caller storage and prohibited syscalls. Its layout
trial cannot settle allocation, release or unknown-size extension. The four
coexisting arrays of the unchanged public `programs/delivery_merge_sort.lua`
(sibling open corpus, file commit 8864812) motivate retaining independent
storage. Fixed tier zero at 0/1/17/315000 returned 0/306/77720/150557. The measured
programs here isolate those lifetimes; they are not a merge-sort speed claim.

## Contract and cost boundaries

One descriptor holds a data pointer, logical count and two private words.
The reference checks the top three count bits before scaling, requests the
exact bytes with private anonymous mmap and publishes only after success.
Linux rounds both length and unmap to pages. Growth first uses existing page
slack, then mremap with MAYMOVE to max(requested bytes, twice current page
span), retrying exact on pressure. The old span is valid under RLIMIT_AS, so
only the new extent can overflow. Errors preserve every descriptor field and
word. Release unmaps the actual span, not the logical count. The fourth word
remains zero. No global state. Zero is a no-op. Register-only leaves except
for two stack saves around mmap; no indirect external dependencies.

Cost budget: at most four live buffers, 32 MiB requested at the largest
scored boundary. One map and one unmap per nonempty one-shot buffer. Normal
growth has logarithmic remaps and linear writes, not one mapping per append;
no repeated rescanning of the growing prefix in timed runs. No handoff of a
raw interior pointer across growth. Cold page faults, actual fill, checksum,
output, syscall and image costs count. No allocator winner is presumed.

## Evidence and limits

`cases.zig` and `coverage.mah` enumerate 49 separate session regions. Ten
floor-interpolated anchors each for n=0..1048576, append-by-one to 256..262144,
cycles=1..32 at 65536 words and every buffer count 1..4 at 262144. Extras:
1/16/256/511/512/513/4096/16384/65536/262144 words, 2×65536 ping-pong,
4×1048576, 16 sequential cycles and two independent seeded mixed regimes
(SplitMix64 from seed shifted by 32 and ORed with mode). All two-buffer
sessions alternate two passes. Digest every word in every buffer before
release. The judge uses volatile payload accesses and checks an independent
arithmetic oracle after each timed session. One warmup then 13 thread CPU
samples, not per-element. Failure paths are correctness probes, not fabricated
CLI inputs: overflow at 2^61 and UINT64_MAX, OOM at 512 MiB and 2^61−1 words,
zero, failure recovery and 128 irregular growth steps interleaved across four
slots, every old word checked, then out-of-order release. An anchored live
buffer survives 576 MiB of cumulative churn under a 512 MiB address limit.

The callable judge checks preserved registers, DF, x87 stack and controls.
Its process-wide seccomp filter additionally needs write, clock_gettime and
exit for the trusted judge. This is **not** proof of entrant compliance; manual
source/disassembly and syscall argument review remain mandatory. The standalone
adapter uses the prior validation, parsing and rendering controls, not a CRT.
Its separate `strace -c` checks counts including execve, ioctl and write,
excludes unreported exit, and requires no memory syscalls at zero. `audit.mah`
links only the reference with an untimed diagnostic caller, reading its own
smaps_rollup inside a new PID namespace. It checks exactly +512 KiB anonymous
and complete return to baseline on each of 32 cycles. No procfs in scored runs.

## Reproduce

Use `ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local`, `just trial-tools`,
`just trial-judge-test` and the following `./zig-out/bin/mahina` arguments:

```
aot/blind/test_dense_alloc.mah
aot/blind/dense-alloc-v1/audit.mah
aot/blind/dense-alloc-v1/process.mah 3 [saved-seed-path]
aot/blind/dense-alloc-v1/report.mah <printed-directory> <fresh-regions.tsv>
```

The private sibling `dense-alloc-v1-trial-runs/` must exist (0700). The
fixed f866d193 ReleaseFast VM and sealed int-arith-v1 Safe previous are
SHA-checked. The scripts and CLI use the same runtime argument; only lifetime
schedule is static. Every output, status and stderr must match tier zero.
Three rotated fresh cold/warm pairs per engine, CPU 3, wait4 user+system and
peak ru_maxrss. A failed file eviction can repeat before launching the measured
process only; never accept resident pages, replace samples or average losses
away. UnsupportedOperation without publication is a refusal, not a timing.

Gate 1 local evidence: `local.2GkIRNMQ/` is authoritative. `local.DmEPpHrK/`
used an earlier caller and preflight, `local.u30eXClN/` aborted on unverified
cold pages (not pooled). On the final run all 49 matched, no warm/cold median
JIT losses, previous refused all 49. Callable .text 272 bytes, no data. ELF
15216 bytes including 4149 text and 10416 rodata. At 262144 one-word appends
one mmap, nine mremaps and one munmap; at 32 cycles 32 maps and 32 unmaps.
Peak reported RSS across 1–32 cycles was 393216–479232 bytes: kernel accounting
can undercount short-lived working sets, so use the independent smaps check,
not this number, to establish actual resident growth and return. Four large
arrays peaked at 33423360 bytes vs JIT 31330304, not a memory win. No claims
about compiler support, bounds, outside transfer or provider results.
