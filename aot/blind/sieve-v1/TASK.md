# Prime count v1

Submit one complete `entry.zig` in a single fenced block and brief notes on
correctness, time and space for every path. No tools or outside material.
Use only this packet and your own trial feedback.

Implement sieve.h. For every runtime integer n from 2 through 4,000,000
inclusive return the number of primes <= n. Equivalently, initialize private
marks 2..n to true, then scan i = 2..n in ascending order. For each true
mark increment the count and clear 2*i, 3*i, ... through n. Only the exact
count is observable. Any equivalent algorithm is legal. Include all setup
and recovery in the call. No persistent mutable state, timed-case recognition,
external preprocessing or cached call results. General immutable mathematical
tables generated in the source at compile time are allowed within the limits.

Linux x86-64 System V, Ryzen 9 9900X, Zig 0.17.0 `build-obj -O ReleaseFast
-mcpu=x86_64_v3 -fllvm -fno-compiler-rt -fno-ubsan-rt -fno-stack-protector`.
Export only `sieve`. No imports, external symbols, allocation, syscalls, I/O,
undefined behavior, control changes, generated code or judge interaction.
Only x86-64-v3. At most 64 KiB stack and 64 KiB static data. Source <= 1 MiB.
Isolated compilation and judging each have 512 MiB and 10 CPU seconds.

Lower ns per whole call is better, no pooled score. Separate regions:

- Ten fixed limits 2 + floor(3999998*i/9) for i = 0..9, plus 1,000,000.
- Private stratified limits covering the whole range and separately 2..4096.
- Private limits within one of a perfect square (roots 2..1999).

Each region uses eight calls per batch, one warmup and 13 timed batches
reusing the same inputs. Mixed regions draw one value per equal-width
stratum (integer boundaries rounded down) in shuffled order. Each result is
stored inside the timed interval and validated outside. Additional correctness
checks include boundaries, transitions and private inputs. A specialization
must handle the entire domain, not just the sampled cases.
