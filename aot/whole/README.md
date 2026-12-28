# Standalone lowering

`just aot-compile script.lua` publishes a sibling Linux x86-64 executable
only after the entire source is parsed, validated and lowered. No runtime,
compiler invocation, source access or workload selector is needed to run it.
The CLI is experimental, not a claim to support arbitrary Mahina scripts.

- **Front end.** Production bytecode supplies the operation semantics, spans
  and lexical binding layout. A bounded constant evaluator handles scripts
  that leave only literals and argument writes. Otherwise the graph builder
  inlines supported calls, assigns disjoint virtual register ranges and
  lowers branches to explicit successors. Values have stable homes across
  backedges. Terminal errors and ordered writes are part of the graph.
- **Storage.** Track table allocation identities across calls. Sequential
  fills reserve their storage once, with Linux anonymous mappings rather
  than a generic table implementation. Missing reads produce nil. Guarded
  equality facts and bounded loop evaluation can prove indexing into fixed
  arrays. Unproved growth and observable sparse borders are unsupported.
- **Optimization.** The optional recurrence pass evaluates a pure counted
  region with a symbolic carry and constant private arrays. Every intermediate
  must fit the inductive domain; otherwise the original control flow remains.
  The result is an ordinary virtual register, not a special output form.
- **Emission.** The allocator reserves callee-saved payload registers for
  high-use values and spills the rest. The emitter generates branches,
  arithmetic, comparisons and table accesses, and includes only needed
  self-contained [text operations](numbers.md). See [bounds](bounds.md).
  Neither a source-language interpreter nor a generic support library is
  present. The system interface is Linux write, mmap and exit.

`just aot-source-test` includes unrelated programs and refusal checks.
`just aot-whole-check` independently tests the five unchanged fixtures,
removing the source and clearing PATH before running each image. It compares
stdout, stderr (normalizing the renamed path only) and exit status against
tier zero. `just aot-whole-bench fresh.json 3` runs nine rotated ReleaseFast
process samples after a warmup. CLI compile time includes publication;
execution includes process startup and output. Neither is a kernel time.
