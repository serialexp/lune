# Changing array checksum v2

Return a single complete `entry.zig` in one fenced block plus brief notes on
correctness, complexity and speed. No tools or outside material. Use only this
packet and your own trial feedback.

Implement the function in ring.h. Both arguments vary at run time. Valid inputs
are 0 <= n <= 1,000,000 and 1 <= t <= 4096. No other inputs will be supplied.
The following specification uses one-based indices, inclusive loops (empty if
start > end), mathematical integers and nonnegative remainders:

    for i = 1 to t: a[i] = i % 13
    check = 0
    for r = 1 to n:
        s = 0
        w = 0
        for i = 1 to t:
            s = s + a[i]
            w = w + a[i] * i
        check = (31 * check + s + w) % 1000000007
        a[(r % t) + 1] = r % 13
    return check

Only the exact return value is observable. Use any equivalent algorithm.
Optimize the whole call, including initialization. No cached answers, input
recognizers for timed cases, work outside the call or persistent mutable state.
General read-only coefficient tables are allowed.

Linux x86-64 System V, AMD Ryzen 9 9900X, Zig 0.17.0 `build-obj -O ReleaseFast
-mcpu=x86_64_v3 -fllvm -fno-compiler-rt -fno-ubsan-rt -fno-stack-protector`.
Export only `ring`. No imports, external symbols, allocation, syscalls, I/O,
undefined behavior, control changes, generated code or judge interaction.
Use at most 64 KiB stack and 64 KiB static data. Use only x86-64-v3.
Zig notes: use `@as(u64, x)` to widen, `@intCast(x)` with known result type,
`+%` for wrapping addition, `@mod` for signed modulo and braces for loop bodies.
Unused locals and never-mutated vars are compile errors.

This is a revised scoring protocol. Optimize the entire specified domain.
No candidate may narrow either input range, skip cases, or choose its own
scoring subset. A specialization must include correct recovery; its cost
counts. Report time and space complexity for all paths.

23 separate scores, lower ns per whole call is better. No pooled winner.
For i = 0 through 9 the anchors are t = 1 + 455*i and n = floor(1000000*i/9).

* Ten fixed-t batches, one per anchor, each with all ten n anchors and six
  private uniform n draws across the entire range.
* Three private mixed batches: stratified across both axes, short prefixes
  (n < t), and the transition n = t plus or minus at most one.
* Ten fixed-n batches, each with all ten t anchors and six private uniform
  t draws across the entire range.

Each batch shuffles 16 copies of 16 input pairs (256 calls). One warmup,
then 13 timed batches with the same inputs, storing each result. Separate
correctness checks span the domain. The isolated process has a 10 CPU-second
limit including all batches and correctness checks. Compilation must fit
512 MiB. All measurements use the same protocol for all participants.
