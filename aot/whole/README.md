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
- **Globals.** Script scalar cells are initialized before entry and shared
  across inlined calls. A unique, dominating function definition can be
  called directly. Installed library descriptors support rebinding; the
  other CLI bindings cannot yet be reassigned. Static
  string values use interned, length-prefixed image data. When arguments
  escape direct output or parsing, startup interns validated argv bytes
  with image literals in one process-lifetime mapping. Missing arguments
  are nil; empty strings and zero are truthy. Branches preserve the selected
  tagged operand, not just a boolean. Live maps remove unused argv loads.
- **Function values.** Rebound globals, local functions, methods and
  table-held closures use tagged environments and shared mutable cells.
  Each lexical activation owns its cells, including captured loop locals.
  `abi.zig` passes an environment and a counted tagged span to one native
  body per callable Proto. Closures hold native entries, not selectors.
  Recursive and indirect calls use the same linked frames, live maps and
  open result spans. Fixed consumers pad with nil or truncate; varargs,
  returns, calls, list constructors and print can consume a dynamic tail.
  Fixed calls (including indirect ones) pass up to two tagged arguments in
  registers. A one-result consumer reads the adjusted first result directly.
  `registers.zig` keeps payloads in callee-saved homes, materializing
  contiguous spans only when needed and spilling live roots at safepoints.
  A fixed direct entry can omit known tags when all incoming edges agree;
  an unresolved edge retains the tagged convention. Anonymous functions
  take their traceback name from the actual caller, not the closure object.
  Inlining is optional (entry calls only, 128 bytecodes per leaf, 1,536 total).
  Reverse call edges propagate effects through cycles; indirect sites share
  a single union of all callable bodies. `--report-passes` includes body,
  operation and image byte counts. Tests scale chains and indirect tables
  from 10 to 1,000 functions; no selector bitset or expansion limit remains.
  The guest limits are 200 frames including entry and 65,536 logical slots;
  tail positions still push a frame. These are distinct from physical
  temporary homes. The compiler accepts at most 1 MiB of source and uses
  signed 32-bit displacements. Generic `for` calls use the same ABI; the
  hidden control survives the body and only nil terminates. A fourth
  closing result is checked for nil or false. Generic loop variable captures
  are refused pending the tier-zero close fix. Other non-counted loop
  header captures, writes of call results straight into captured cells and
  first-class host functions are not generally supported.
- **Installed functions.** `library.zig` emits just the selected entries,
  with one permanently marked descriptor per native identity. A direct
  call and a call via an alias, table or rebound global receive the same
  counted argument span; failures return to the caller for the source
  location and traceback. `ipairs` and its iterator support both paths.
  A known iterator over a table probes the current index directly and stops
  at the first nil, with no cursor, snapshot or ordering metadata.
  `pairs` returns the original `next` descriptor even if its global was
  rebound. Known loops step directly; aliases use the same live traversal.
  `order_flow.zig` propagates demand back to allocation sites, conservatively
  including escapes, cross-stripe copies and bodies exceeding its work limit.
  Ordered tables alone reserve an untraced trailer of 32-byte records in
  their bucket mapping. Live keys and values stay in traced buckets; deleted
  controls retain scalar identities, not managed references. Generated code
  maintains order through growth, deletion, migration and reinsertion.
  `math.abs`, `floor`, `fmod`, `min` and `max` use the same entries through
  aliases, tables, captures and open argument spans. Extrema compare mixed
  operands exactly without rounding integers through binary64. Ties keep
  the earlier argument. `fmod` uses truncated rather than floor division.
- **Managed values.** Fixed list constructors up to 251 items use emitted
  size-class allocation, tagged root maps and iterative mark/sweep. The
  compiler's `--stress-gc` collects before each managed allocation;
  `--slab-kib=N` selects a power of two from 8 to 1024 for experiments.
  No collector is emitted for graphs without managed sites. Large and
  dynamic packed arrays are still handled separately.
- **Fixed fields.** Closed sets of literal field names use tagged slots
  after the list storage, shared by aliases and inlined parameters. Slots
  start as nil; changing a field's type does not change other offsets.
- **Storage.** Track table allocation identities across calls. Sequential
  fills reserve their storage once, with Linux anonymous mappings rather
  than a generic table implementation. Missing reads produce nil. Guarded
  equality facts and bounded loop evaluation can prove indexing into fixed
  arrays. Otherwise the whole graph uses stable headers and growable
  tagged key/value buckets. Logical array extent, occupancy thresholds,
  migration and border search are independent of the physical mask.
  `--load-eighths=N` experiments with occupancy limits from 3/8 to 7/8.
  Nested tables, cyclic references, identity keys and script globals use
  this same representation. Dynamic receivers check their tag; reassignment
  on a backedge invalidates the entry layout. Printing a table or closure
  assigns a hexadecimal display number at first conversion, independently
  of allocation and hashing. Unresolved string methods are still refused.
- **Optimization.** Specialization is by operation and storage facts. There
  is no quotient-grid or modular recurrence replacement. Historical witness
  scores are not compiler results.
- **Emission.** One CFG worklist joins possible tags over all predecessors,
  including backedges and inlined returns. `typed` uses only converged facts
  to remove repeated checks and fuse comparisons. A four-million-cell and
  eight-million-edge-cell budget bounds the analysis; exceeding either keeps
  tagged instructions. The allocator weights uses inside backedge intervals,
  chooses callee-saved GPR and XMM homes, preserves the latter across leaf
  calls and spills the rest. The emitter generates branches,
  arithmetic, comparisons and table accesses, and includes only needed
  self-contained [text operations](numbers.md). See [bounds](bounds.md).
  Neither a source-language interpreter nor a generic support library is
  present. The Linux interface includes write, mmap, ioctl, signal mask and exit.
- **Operators.** Integer and float `//`, signed negation, integer-only bit
  operations, short-circuit scalar values, repeat backedges and fixed or
  statically sized local call results lower directly. For a variable base,
  only constant exponents 0 through 16 are supported. `power.zig` keeps
  products normal until the final rescaling; plain repeated multiplication
  can differ on subnormal results. Dynamic exponents are refused.

`just aot-source-test` includes unrelated programs and refusal checks.
Both gates build the Safe primary compiler and a Fast peer. Each compiles
at the same source path; compare published bytes, diagnostics and reports
before running the primary image. `just aot-whole-bench` alternates both
compilers and reports their publication medians separately. The single
`primary` setting in `build.zig` selects the normal compiler.
`just aot-whole-check` independently tests the five unchanged fixtures,
removing the source and clearing PATH before running each image. It compares
stdout, stderr (normalizing the renamed path only) and exit status against
tier zero. `just aot-whole-bench fresh.json 3` runs nine rotated ReleaseFast
process samples after a warmup. CLI compile time includes publication;
execution includes process startup and output. Neither is a kernel time.

## Call opportunities before lowering

`--call-census` compiles to production bytecode only, writes one row and
publishes no executable. Count nested prototypes (not the entry chunk), and
all static CALL instructions (including builtins). `general` counts fixed
nonvariadic signatures with at most two parameters, including object and
effectful code. `integer` is a narrower candidate: integer literals and
arithmetic (+, -, *), comparisons, branches, copies and guarded self calls
with a single result. These are structural opportunities, not type proofs.
`fixed` excludes open-argument calls. `named` matches fixed sites to unique
prototype names via bytecode origins; aliases and unnamed targets can be
missed, and a matching name is never proof that a binding cannot change.
`general_sites` and `integer_sites` partition candidates by those signatures
(the integer subset is also counted in general). Count before lowering so
unrelated unsupported operations don't censor the sample.

## Development pass check

`just aot-check-directory <trusted-directory> [odd-reps] [cpu]` recursively
checks `.lua` and `.mah` files with default arguments. It copies each input
to a private scratch name, compiles there, and only runs programs accepted
by the compiler. Use **trusted scripts**; this is not a sandbox. Requires
Linux `perf stat` task-clock access, `fd` and `sha256sum`. The same source
path goes to tier zero and the JIT. All three must agree on exit status,
stdout digest and stderr. Program output is streamed through a digest so
large output does not change the check or require an unbounded capture.

Use `.zig-cache/aot-compile --report-passes [--disable=NAME] script.lua`.
The normal one-argument command is silent. Add `--code-map` to report
contiguous `range START END PART` intervals relative to the ELF entry (not
file offset zero) for native CFG images. The end is exclusive. For PIE cycle
samples subtract the mapped base and entry offset from the recorded PC.
`--report-passes` counts image bytes from entry, excluding the ELF headers. For each changed pass the check
recompiles with that pass disabled and checks the result against tier zero.
A different binary is counted once, a refusal marked `required`, and a
byte-identical result is not counted. Deltas are disabled minus enabled,
compile/run in milliseconds. Disabling a prerequisite can also remove
dependent passes; these are marginal measurements, not additive speedups.
Reported totals include negative and noisy deltas. The examples are controls,
not independent speed evidence. Use real and unseen programs before claiming
a general gain.

`just aot-compare-compile <saved-compiler> <directory> [odd-reps] [cpu]`
only compiles. Use a compiler saved before a compile-cost change. Each
candidate publication must compare byte-for-byte with a fresh baseline
using the same source name, or match the first line of the baseline refusal.
The six timing columns are median before/after, range before, range after
(task-clock ns). For the separate parity and ablation gate use the directory
check above.
