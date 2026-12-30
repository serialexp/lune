# 98 — A collectible bootstrap generation

Status: draft, not yet implemented
Owner: @brave-owl
Last updated: 2026-12-30

## Implementation status

### Done

- [x] **Census.** Measure roots, traced objects and cycle counts.

### Outstanding

- [ ] **Installation.** Batch native storage, intern field names and provision module maps from the registry.
- [ ] **Collection.** Certify and skip leaf-only hash parts and the corresponding leaf suffix; revoke on change.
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
certificate. Only consider the bootstrap prefix (bound it by registry size and
an explicit object-id ceiling recorded at installation; never scan an unbounded
user hash for certification). For a reached bootstrap table whose hash contains
only scalar or leaf keys/values (strings and unbound, host-free natives), mark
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

One bounded pass over the bootstrap population and maps, one native slab,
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

Grok round 3: both blockers resolved.

## References

Docs 03, 28, 49, 61 and 76; `src/gc.zig`, `src/interp.zig`, `src/table.zig`,
`src/nativegen.zig`, `src/keyframeser.zig`.
