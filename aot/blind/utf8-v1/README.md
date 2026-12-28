# UTF-8 validation — before invitations

Tier zero validates every argument, including unused ones, before any
program output (`src/interp.zig:2765`, `src/main.zig:862`). Invalid input
writes `mahina: error: command-line argument is not valid UTF-8` plus newline
to stderr and exits 1. The [packet](TASK.md) measures one validation only;
argument iteration and error reporting are generated control flow.

`aot/whole/utf8.zig`: unrolled ASCII scan and scalar continuation checks.
Every read beyond a lead is dominated by a nonzero predecessor. O(n) time,
constant state. CPU 3, five process medians, 13 batches of 32: short ASCII
5.97 ns, empty 3.75, 131071 bytes 43563.16, mixed 19750.75, early error
4.06, late 20863.44, truncated 18311.16. All 18 regions in
`~/Projects/utf8-v1-trial-runs/own/results.json`. Untimed checks sweep all
nonzero leading byte pairs with 1..4 byte lengths and continuation suffixes.
