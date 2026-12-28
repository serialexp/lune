# Dense allocation — first round

Freeze a5ca35ba, replay 1a66cf39. One request per authorized route, no
retries. Verified the prompt bytes, model requests and recorded argv against
the packet and read each answer. No apparent tool use or outside context.
Neon ran masked with --no-server; neither its model nor Codex's was reported
independently. Private ../dense-alloc-v1-trial-runs/ includes the three -r1
directories with response and transcript digests, audit/inspect helpers,
local.2GkIRNMQ seed, own/, process-path pointers and score/native/paired
reports. No compiler admission.

Inspected source and GCC disassembly before scoring. Bytes below are executable,
allocated immutable (including unwind and notes), then writable. No imports,
FP control changes, unbounded stack or syscalls outside the allowed set seen.

- Claude C, 3081/480/64576. Bitmap covers 63 units; nonzero sentinels for
  trailing-zero counts and shifts bounded by 63. Relocate to disjoint runs,
  cache at most one mapping while another buffer lives, drain at final free.
  Syscalls 9/11/25/28: MAYMOVE and exact retries, huge-page and populate-write
  advice. Address guard above 2^47 is beyond the 512 MiB process limit.
- Codex C, 2988/416/65536. Ordered live descriptor lists bound capacity by
  next address. A move overlapping the excluded old interval can only slide
  left, permitting forward copy. Single-occupant remap, 32 MiB arena reserve
  with exact retry and one conditional cache. Syscalls 9/11/25/28, huge-page
  advice. Cold invalid-owner trap unreachable for valid live descriptors.
- Neon C, 10363/536/65472. Inline, pool, break arena and mapping, calls
  9/11/12/25/28. Rejected before linking: executable budget 8192. Retained
  isolated inspection even for the rejected object; no score or repair.

CPU 3, serial, five processes × 13 sessions per region, rotated independent
entries. Matched three warm/cold pairs per engine and strace separately;
49/49 parity and zero median JIT losses for each accepted entry and reference.
16 callable AB/BA pairs vs own. Faster/slower/split counts require both order
medians to agree; these are not aggregate rankings. Full ranges, RSS, ELF,
calls and sibling activity in the TSVs.

| Entry | 1 word ns | 1M words ns | grow 262144 ns | 32 cycles warm/cold µs | peak B there | calls there | ELF B | vs own |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| Own |1583|1180521|567653|2458/2490|401408|67|15216|–|
| Claude |100|421690|506930|2064/2094|405504|99|18864|48/0/1|
| Codex |100|420538|554699|2536/2562|409600|67|18712|29/10/10|
