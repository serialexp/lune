# Prime count v2

Use only this packet and your private ziglab check tool. No outside material,
other tools or external commands. You have one 30-minute session. Iterate as
often as you need within it. Start by verifying the tool with a small example.

Call check with strings entry (the complete Zig submission) and probe (your
separate Zig test file). Example probe: `extern fn sieve(n: u32) u32; export
fn probe() u32 { return sieve(10); }`. Only probe may import sieve. Return a
u32 of your choice: e.g. check many answers and return the first failing n,
or repeat calls and return a checksum. You get compiler diagnostics or the
result and whole-probe CPU ns, not private judge feedback. Optional listing=true
includes object sections and truncated disassembly. Omit unchanged strings;
find and replace strings edit one unique substring of the retained entry
instead of resending it. Failed builds retain edits. No other file operations.

Finish with a successful check of your final entry. The last successfully
checked entry is the submission; do not repeat the source. Return brief notes
on correctness, time and space for every path and what you tested.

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
