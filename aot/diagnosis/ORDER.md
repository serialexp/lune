# Steering #30521

Bart's question, and Bart is right: what is the point of an AOT compiler no smarter than our JIT? Hold the allocation packet and don't freeze it; the foundation comes first (Rule Z-7).
What I found in the code: aot/whole/facts.zig gives `any` for every .load, .get_field, .get_slot and .global_read, for call results without a summary, and for parameters without a signature. So as soon as a value goes through a table, field or global, everything known about it is lost, and it becomes a 16-byte tagged value with run-time checks and a general lookup. The JIT at least observes the real types. We hold the entire program and use almost none of it. Results on programs you can see, AOT/JIT CPU: route_cost_matrix 7.8x, delivery_merge_sort 7.8x (147 MB against 10 MB in tier 0), latency_radix_sort 4.1x, reservoir 2.2x, excitable_tissue 2.0x, reporting_tree_rollup 1.6x, smooth_sensor 1.6x.
Do this, in order:
1. Diagnosis on the open corpus: per program, how many dynamic tag checks, hash lookups, allocations, indirect calls and boxed loads run, and how many of them the full program text already decides. Real counts from instrumented runs, against the instructions the JIT's traces execute.
2. For at least six unrelated open programs (include the seven above, plus records, closures, methods and strings), write the native program a good engineer would write by hand with the same semantics, in Zig or assembly. That's the ceiling. Report the gap: hand-written, AOT, JIT, tier 0, in time and memory. This is the "work backwards from measured native code" that the skill asks for and that we skipped.
3. From that, a new design: whole-program inference as the base, the tagged object as fallback only where the program is really dynamic. Consider at least: element, field, global, parameter, result and capture types through every table and call; allocation-site shapes with fields at fixed offsets and no hash part; unboxed int/float/bool arrays and record arrays; escape and lifetime analysis, so objects live in registers, on the stack or in regions, without collection; known call targets, specialized bodies and inlining; bounds, nil and overflow checks proven away or hoisted; loop optimizations across calls. Say for each what must be proven, how a failure degrades locally instead of for the whole program, and what it costs in compile time. Compile time matters as much as run time.
4. Say honestly which parts of aot/whole survive, which get replaced, and why.
The bar: slower than the JIT on any program is a defect, and "beats the JIT" is only the floor; the target is the hand-written version. No compiler edits. One design review round as Rule Z-9 describes, then the trials follow the new design. Send me 1 and 2 as soon as you have numbers.

## Addenda

#30537: diagnostic-only Valgrind namespace; never use for official timings.
#30548: first two or three programs first; report if direction already settled.

Design input 3c77f21b: unknown values entering typed loops: classify start/step/bound once at entry, integer/float variants, exact errors; open numeric_for_tonumber_argv.lua ded81e1. No arg-specific handling.
## Superseding #8b49cbc7

Agreed, the direction is settled. This narrows step 2 of #30521: no more dense integer-array programs, so skip latency_radix_sort, reservoir and excitable_tissue. Do four more, one per class the design still has to answer: delivery_merge_sort (many short-lived tables, 147 MB), records (reporting_tree_rollup), closures/methods, and strings. The compiler refuses strings today, so that one is hand-written against JIT and tier 0 only.
For each of the six, including the two you have, say in a line or two what the hand-written version keeps and drops: integer overflow behaviour, bounds and nil checks, input parsing, output, and whether Zig vectorized it. It may only drop a check that the program text proves away; otherwise the ceiling is unfair. For route and sensor, also split the gap roughly: how much comes from representation (hash, tags, boxed values), how much from register use and code quality, how much from vectorization or loop transformations. That split decides the order of the design.
Then write the design straight away. Send the four results together with the split, not one by one.
## Bart correction a7cc32c9 (supersedes earlier Zig allowance)

All six whole programs must be handwritten x86-64 assembly, including startup, memory and output; report bytes and system calls. Keep first two Zig runs as Zig/LLVM comparison only. Remaining four assembly directly. Explain every sequence by general facts; compare representation/code quality/vectorization to assembly. Beat LLVM or explain exactly why not. No compiler edits.

7ed7d3bb: future trial entries entry.c or entry.S only, own reference assembly. Finish six assembly references first.
