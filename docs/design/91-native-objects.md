# 91 — Objects in standalone native programs

Status: partial — native frames, register homes, tagged arguments and cross-frame collection implemented; traversal, libraries, dynamic text and input outstanding
Owner: Bart + agents
Last updated: 2026-12-28

## Implementation status

### Done

- [x] **Shared lowering.** Mutable payload/tag homes, CFG type joins and disjoint inlined calls exist on experiment/aot. Precise maps are computed separately on the lowered graph.
- [x] **Globals.** Scalar script globals and direct global functions without an emitted heap or collector (`aot/whole/globals.zig`).
- [x] **Baseline.** Measure allocation, field lookup, hashing and iterative marking on small and large heaps ([local controls](../../aot/blind/objects-v1/README.md)).

- [x] **Values and roots.** Generated slab allocation and iterative tracing use live tagged slot maps. `aot/whole/test.mah` exercises collection before every allocation.
- [x] **Tables.** Checked growth, mixed layouts, nested constructors and cycles use stable headers and tagged backing storage.
- [x] **Environments.** Closures share traced cells; methods evaluate their receiver once.
- [x] **Calls.** `aot/whole/abi.zig` emits one body per callable Proto, checked recursive frames, open spans and varargs. Suspended callers publish precise root maps. Direct entry and bounded leaf inlining are optional. `test_calls.mah` checks depth, slot limits, output, errors, GC and graph scaling.

- [x] **Call attribution and first register entries.** Shared cold paths, tagged direct and indirect arguments, adjusted first results and solved per-value homes. See `aot/whole/performance.md` for the measured limits.
- [x] **Argument values.** Preserve selected tagged operands at joins; intern live argv strings with literals once. Gate Safe and Fast compiler images together.

### Outstanding

- [ ] **Traversal.** Generate live `next`/`pairs` including runtime strings, and `ipairs`.
- [ ] **Order elision.** Omit bookkeeping for unobserved sites and statically ordered descriptors.
- [ ] **Library calls.** Share checked signatures and first-class builtin entries across direct, aliased and rebound calls.
- [ ] **Call tuning.** Defer further tuning until call-heavy independent programs compile.
- [ ] **Errors and metatables.** Add protected call edges and metamethod dispatch.
- [ ] **Text.** Add dynamic strings, conversions, comparisons, patterns and string/table library operations.
- [ ] **Input.** Generate file operations, reads, line iterators and close paths.

## Why this exists

A proof can remove a check, not define which tables the language accepts.
One generated object model must survive aliasing, shape changes and cycles.
The compiler emits only reachable operations through its own IR and x64
emitter. No interpreter, copied VM routines, host library or support binary.

## Values and layouts

Keep a 16-byte value (64-bit payload, tag) at dynamic joins, in globals and
in general table slots. A pointer payload identifies a nonmoving header
(kind, mark state, size class, semantic ID, metatable and intrusive mark link). Static
name resolution assigns one initialized-to-nil global cell per binding;
reads see the last write, including changes of type. Direct calls require a
proved binding; otherwise a closure holds a relative entry and environment
of shared mutable cells. The native ABI passes actual count, argument and
result spans, environment and caller frame; fixed calls pad/truncate and
open calls preserve count. Methods pass the receiver exactly once.

Use stack slots for proved bounded, nonescaping objects; omit allocation
and GC code entirely where possible. A potentially escaping object starts
on the heap. Keep a stable table header across transitions. A private
packed array or fixed field layout is legal only with an exact descriptor;
a miss builds general tagged storage, copies existing live keys and swaps
the descriptor and payload together. Keep both old and replacement storage
rooted until commit. Never retain an interior pointer over growth or a
collection. No stale field cache survives a descriptor change.

The general table tracks tier-zero logical array size separately from
physical capacity. Reproduce its density decisions, migration, normalization
(including -0), deletion and border search. Geometric backing growth and a
bounded-load hash index give amortized constant-time insertion. The original
lazy sorted index cannot recover insertion history. Bart, 2026-12-28, master
`06f2d89d`: `next` resumes from its normalized control in the *current* table.
Visit array indices from zero skipping holes, then live hash bindings in
insertion order. Overwriting preserves position, nil removes, re-adding
appends. Additions are visible to live controls. A deleted hash control can
resume until a new hash binding is inserted; expired or unknown hash controls
end the walk without error. Array holes remain resumable. Growth may skip or
revisit keys after migration. `ipairs` starts at one and stops at nil. Hashing
never uses addresses. Compare against `src/table.zig`, `src/stdlib/base.zig`
and `src/hash_part.zig`, including mutation, growth, GC and nested walks.

Strings are immutable interned UTF-8 bytes with byte and codepoint lengths;
the weak intern index does not keep objects alive. File handles carry a
logical ID, descriptor, buffer and closed state. Reads and pattern matching
root input and partial results, never interior cursors alone. Generate
ordered effects and explicit close; reject unsupported host and metatable
operations at compilation, including collection controls, weak tables and
finalizers. The current VM has no weak references or finalizers (`src/gc.zig`).

## Conditional order bookkeeping

Bart, 2026-12-28: a table proved never to reach order observation must have **no
order storage or order writes**, including reserved-but-unused fields. Derive
observers from the installed builtin implementations, including `next`,
`pairs`, JSON encoding and any other traversal with the same order. With no
reachable observer omit all order machinery. Otherwise propagate observable
allocation sites through aliases, fields, captures, arguments, returns and
unknown calls. If flow cannot exclude a site or exhausts its analysis budget,
record order there; never refuse a program on this account. Bound and measure
analysis work and compilation time on large and adversarial graphs.

When a fixed descriptor determines order, keep it in static data with no
per-instance bookkeeping. Distinguish different insertion sequences for the
same field set. On deletion and reinsertion, transition before the descriptor
stops describing the order. Check both cases, including mutation during
traversal. Do not reconstruct order from physical bucket or allocation order.

## Identity is not a pointer

Keep ID assignment and key comparison behind separate replaceable operations.
Before `06f2d89d`, key order depended on creation IDs and dynamic string
traversal could not reproduce intern lifetimes. Insertion order supersedes
that refusal: hash positions belong to bindings, not string objects. Deleted
controls must not retain their keys or match a recycled object address.
Bart's 2026-12-28 decision replaces the output refusal: assign printed IDs on
first conversion, independently of allocation and key identity (master
`5eab9a42`). Do not simulate intern lifetimes.
Test remaining traversals under ASLR, stress and ordinary collection.

## Native control transfers

Steering, 2026-12-28: compile every callable Proto once. Never expand the
set of possible callees at an indirect site; load the entry from the actual
closure. A direct target may use register arguments or a bounded inline copy;
exhausting a specialization budget leaves the ordinary tagged call. Propagate
result, effect and collection summaries to a fixed point through cycles. The
scaling checks are chains and table dispatch at 10, 100 and 1000 functions.

Use an explicit bounded value stack and check register capacity and the
200-frame limit (`src/interp.zig:185`) before pushing even an inlined call.
Reserve checked machine-stack headroom for slow paths and separately cap
native reentry at 200. Raise tier-zero StackOverflow, not a signal. No
unbounded host recursion. Each call has a normal and exceptional return.
A raise roots its value before unlinking frames. On the exceptional edge
close open captures into shared cells, discard pending result spans and
restore the caller root map before propagating. A protected call consumes
that edge as false plus the error; xpcall invokes its rooted handler under
its own error boundary. With no handler flush output, emit the located
tier-zero diagnostic and exit 1. Until implemented, reject protected calls.

Reserve a traced nullable metatable reference. Missing reads, absent-key
writes, non-function calls and failed primitive arithmetic enter checked
slow paths for __index, __newindex, __call and operator hooks respectively;
use ordinary native call and unwind edges, with the same chain limits as
tier zero. Reject metatable installation until those paths exist.

## Precise collection

The allocator computes backwards live-in sets over every successor. At each
allocating instruction or call, spill live pointer-capable registers and
record exact offsets and tag tests in a compact map. Link suspended frames
with the appropriate map; trace global cells, environments, open result
spans, temporary owners and live stack objects by descriptor. Initialize
slots before publishing a root. A partially built object exposes only its
initialized prefix. No arbitrary stack scan and no recursive marking.

Inline a size-class free-list pop or slab bump with byte accounting. Large
objects get dedicated mappings. On exhaustion replenish a slab; collect
before allocation when charged bytes since the last sweep reach
`max(64 KiB, live bytes + live root-map bytes)`, or at every allocation in
stress mode. Trace with an intrusive grey list, sweep allocated slots,
rebuild weak intern links, release empty slabs and reclaim large mappings.
Charge actual class and backing sizes. Scan allocated slots, not address
space or unused slab capacity. This amortizes full traversals over newly
allocated bytes. On mapping failure collect once and retry, then emit a
located allocation failure; OS overcommit kills are outside the contract.

## Decisions and checks

Steering, 2026-12-28: nonmoving generated collector, no paid rounds, one
review. The checklist is the landing order. Compare time and peak memory
with tier zero and JIT for unrelated workloads, including cyclic graphs,
deep lists, resizing during iteration, type changes and escaping siblings
sharing cells. Use countable work and root-map assertions in tests, not
wall-clock thresholds. Choose slab sizes and load factors by matched native
measurements, not by a single script.
## Review

2026-12-28, steering review: accepted all six changes. Globals precede
collection, traversal indexing was originally lazy (superseded above), ID policy is replaceable, and
unwinding, the metatable field and bounded recursion are part of the ABI.
