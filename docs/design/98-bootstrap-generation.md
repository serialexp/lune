# 98 — A collectible bootstrap generation

Status: implemented; final performance and verification runs in progress
Owner: @brave-owl
Last updated: 2026-12-30

## Implementation status

### Done

- [x] **Census.** Measure roots, traced objects and cycle counts.

- [x] **Installation.** Batch native storage, intern field names and provision module maps from the registry.
- [x] **Collection.** Certify and skip leaf-only hash parts and the corresponding leaf suffix; revoke on change.
- [x] **Intern churn.** Test the peak-occupancy rule for shrink.

### Outstanding

- [ ] **Verification.** Exercise mutations, identity, restore, OOM, modes and the board.

## Why this exists

At 9c752692 a fresh VM has 59 direct root edges but 373 objects (191 strings).
With default CLI groups and concat's arguments it has 60 and 457. Growing
strings takes 19,063 collections and 8,864,295 gray pops. Scalar takes 180 and
84,600. The empty command takes no collections. This is two problems: the
installer repeats lookup, allocation and growth per field, then the collector
reconstructs the same proof of life per field, even rethreading the intern
chains. The measured native concat cost is 800.4M vs 674.7M in v0.2.0.

## Decisions (2026-12-30)

Keep the ordinary per-VM heap image, including allocation order and visible
iteration. Shared headers or immortal strings would change ids after removing a
library and re-interning a key; shared mutable maps would break isolation.
Use the existing comptime templates, copy unbound builtins into a per-heap slab
(no host or bound natives), still linking each at exactly its old point. Dead
slots are unlinked, not reused. A dedicated header flag makes `destroyObject`
skip `Native.destroy` on these slots in sweep AND deinit. Free the owning
slice once, after the list walk, including partial-init unwind. Keep
manual, bound, repeated or late registrations on the ordinary path when the
slab fills. Derive module ordinals, capacities, ASCII field hashes and lengths
at comptime. Cache module pointers only within one installation call: no guest
code runs there. Reserve only fresh maps, preserve insertion order, and leave
actual group selection and first use of each key at their old allocation sites.
Use full VM teardown on partial construction; no shared allocator or singleton.

## Proof of life

After the first **successful** ordinary sweep, build a bounded, optional
certificate. Consider only new module tables tagged by registry installation
before this first sweep. Use provenance, not an id ceiling: a late system
install can encounter guest tables. Cap candidate maps at 512 slots. For a
reached candidate with string keys and only scalars or slab natives as values, mark
its hash clean. Only those leaves qualify. Never certify the globals, mixed maps, bound cells,
arrays, files or metatable edges. Marking and sweep on this cycle are ordinary.
Partition qualifying live leaves into a contiguous suffix of the existing
object list. All unswept objects remain enumerable. Leave the suffix black;
paint it black explicitly AFTER normal whitening, count its objects/strings.
For sparse tables of up to 4096 buckets, build a separate head image starting
from nulls, threading only suffix strings through it. Immediately copy it into
the live buckets and relink all younger strings. On EVERY valid sweep replace
`@memset(strtab, null)` by `@memcpy(strtab, image)` BEFORE destroying any
young strings, then prepend only young survivors and skip the suffix. Thus no
dead young link remains in the live table. Future insertions prepend and
do not mutate existing links. BOTH `strtabRehashChain` (hits too) and successful
`strtabRebuild` invalidate the image synchronously before editing links. When
invalid, sweep still skips the suffix for liveness, but rebuilds its intern
entries explicitly, including dense survivors in the normal resettle list.
Rebuild the image at sparse geometry changes if under the cap. Larger or dense
maps use this same uncached fallback; no resize disables the generation.
No fallible memory operation after mutation: optional cache OOM falls back to
uncached. Count suffix strings exactly once regardless of path.

On later collections walk all normal roots, arrays and metatables as usual.
When a marked table has the clean bit, skip only its hash scan and increment a
counter. Compare against the number certified, **after** saved stacks. Every
certified table was reached iff the counts agree (no bit copies or new grants).
Then every skipped object still has a witness. Sweep stops at the suffix and
starts survivor counts at its population. Otherwise revoke before trace
invalidation and weak-display cleanup: whiten the suffix, preserve surviving clean
bits as candidates but turn off skipping with a heap-wide active flag,
rescan hashes of reached certified tables (including dirty ones if necessary),
re-mark immutable root leaves and all other edges into the suffix. In practice
restart the entire mark from white, including suspended stacks; no new capacity
needed, no second sweep or pacing change. A lost table may be dead, dirty,
or still reachable through a different alias; the ordinary mark decides.
No certificate in restored/bare or indexed VMs. No persistence, no change to
keyframes (all unswept objects sorted by id), display ids, pins or counters.
On revocation discard the head image, not the live table. Re-certify only
surviving clean tables, never dirty ones, after the ordinary sweep: the set
strictly shrinks, so at most one extra mark per original certified table.
The first pass consumes the module provenance bit; every later pass takes only
still-clean candidates. Rebuild the suffix from scratch from their current
edges after each ordinary sweep, clearing old suffix membership on revoke.
Capture provenance on creation of module tables only, not by id range alone.
Use explicit per-object flags, not a prefix assumption, to qualify leaves.
No reliance on root names or slots remaining fixed: certify only table-witnessed
leaves. Do not certify a table containing user heap values or non-string keys.

## Writes

Only hash mutation can destroy a witness while keeping the table. Clear the
clean bit at `Table.set` and `setHinted` including raw setters, migration and
host calls. Extend `GcHeader.isWritableTable`’s mask to exclude clean tables so
`opSetField` and `opSetIndex` direct node writes fall through to `indexSet`,
which clears the bit via `Table.set`. A clone starts with a fresh header. Restore constructs uncertified
maps. No eligible key is an integer (require string keys), so array migration
cannot silently remove one. Always trace metatable and array edges. For direct
`hstore` (including sunk stores, adapters and restore descriptors), make the
existing writable table guard reject clean hashes in both tiers, prologue and
body. A miss reexecutes in the interpreter which clears the bit. Do not change
`isReadonly` or the meaning of freeze. Do not grant clean bits to fresh tables
whose writable guards can be elided: require bootstrap provenance. A store can
only remove the optimization, never change language semantics. Safe builds
check the proof against the live hash contents. No dependence on the no-op
`writeBarrier`.

## Scale budget and tests

Two linear walks of the surviving list on certification (select tables, then
partition leaves), with bounded hash scans of registry tables only. One native slab,
one capped head image (4–32 KiB on 64-bit), no per-cycle allocation, no change in ordinary
object size. No per-item cache for arbitrary user tables. A normal cycle costs
O(young objects + unspecialized edges + buckets + roots), not O(fields in
untouched libraries); revocation costs one extra mark per shrinking cohort. No
I/O, locks or serialization on this path. Aim to halve gray pops on default
CLI workloads and recover the release instruction delta on growing strings
and short startup without shifting costs to other scripts. Compare cold and
warm work on the board and independent programs. Tests compare optimized and
ordinary heap sets, ids, live counts, triggers and keyframes after overwrite,
deletion, removal of a whole module, aliases, JIT and host writes, metatables,
collision promotion, group changes and collection failure. Gate on Exodus.

## Review

Grok round 1: accepted the two direct interpreter lanes, explicit post-sweep
coloring, synchronous invalidation and extraction of sparse chains, explicit
slab destruction, and the 512-bucket cliff. Growth now degrades only the head
cache, and dirty tables drop individually from the next proof.

Grok round 2: specified the head copy on every sweep and preserving clean
candidates across restart; the active flag, not clearing those bits, selects
the ordinary re-mark.

Grok round 3: both blockers resolved. One post-implementation review by Grok
found no correctness issues in the generation, installer or store guards.

## Measurements and follow-up

The instrumented shadow counts calls of the root visitor and pops from the
gray worklist. Fresh VM and CLI roots, object counts and strings were unchanged.
The CLI certified 279 objects via 15 tables. Gray pops fell from 8,864,295 to
3,545,997 on growing strings (19,063 collections, 467 objects at exit) and
84,600 to 34,659 on scalar (180 collections, 750 at exit).

The first board exposed an intern call boundary in the general path: keeping
`internHashed` inline removed it. A longer string-churn profile then showed
`strtabRebuild` accounting for 53% of branch misses: shrinking on *survivors*
alone can undo every grow, which also invalidates the generation image. Since
only sweep removes strings, the pre-sweep count already measures peak occupancy
for that cycle. Require that peak to fit in half before halving. This retains
at most one extra doubling after a burst, with no new counter or per-insert
work. The next quiet cycle can shrink normally. On 4M scalar iterations,
branch misses fell from 6.91M on master (8.70M before this follow-up) to
3.37M, and elapsed time went from 206 ms (228 ms) to 181 ms. The same
policy cut instructions in `io_lines` by 3.04% against the initial generation.
No change to the census, allocation sequence or GC thresholds.

## References

Docs 03, 28, 49, 61 and 76; `src/gc.zig`, `src/interp.zig`, `src/table.zig`,
`src/nativegen.zig`, `src/keyframeser.zig`.
