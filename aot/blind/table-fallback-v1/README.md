# Phase 2C Gate 1 packet and reference

`TASK.md` and `table.h` are the complete participant packet. The reference and
the judge stay local. The unchanged public behavior control is
`../aot-open-corpus/memory/workloads/growing_replaced_tables.lua`. It replaces a
growing uniquely owned table and reads its final contents. The isolated checks
run the original script at 0, 1, 17 and 4096 entries per stage and compare the
pinned tier-0 output with the sum computed independently over four fill bands.

The reference uses one identity per table, separate from its buckets. Backward
shift deletion repairs the occupied probe chain in one pass, so delete waves do
not accumulate tombstones. A 3/4 load threshold bounds ordinary probe lengths;
adversarial keys can still form long collision clusters. The scratch and owned
tables reserve capacity when their entry counts are available, then recycle
backings by size class at each lifetime boundary. The caller-owned reference
arena uses a 30,792-byte frame and places blocks of at least 256 KiB in
dedicated anonymous segments. A dynamic session has at most 64 tables and
524,288 writes. For per-table peak occupancy `p`, the biggest bucket class has
at most `8 + 8*p/3` buckets. All classes visited by a table together cost less
than twice its biggest class, so fewer than 86 MiB of blocks are allocated even
without recycling across tables. Regular classes total at most 16 MiB of those
blocks. Charging one additional block for stranded space at each segment end,
rounding dedicated allocations to pages, and allowing for the partially used
regular segment keeps the total below 128 MiB. The shared index grows on demand
and logical aliases have distinct stable IDs for distinct referents.

The standalone wire format is little-endian. A 32-byte header starts with a
32-bit kind. For kind 0 the next words are table count, operation count, and a
full-output flag, followed by zero padding and the `TableOp` array. For kind 1
the header contains `TableLifetimeIn` immediately after the kind, followed by
one padding word. The output is four 64-bit words. For dynamic input these are
two ordered digest words, observation count and function status. Full mode
appends each exact 24-byte observation. Lifetime mode returns all three
aggregates and function status. The isolated functional checker uses full
mode in every dynamic region and compares output files byte for byte. Timing
uses the compact output except for the boundary region. The Zig oracle checks
the full typed output independently on every callable invocation, including
every timed sample when timing is authorized.

## Reproduction

From the checkout root, run with the pinned ReleaseFast engine. The test builds
only local artifacts in `/home/bart/Projects/table-fallback-v1-trial-runs/`, then
runs the Zig oracle tests, the callable judge in Bubblewrap with seccomp, the
freestanding caller, the same-process audit, raw pinned tier-0 parity, and the
unchanged replacement control. The two judge seeds are `1` and `4294967295`.

```sh
/home/bart/Projects/cli-number-v1-trial-runs/gate1-vm/mahina aot/blind/test_table_fallback.mah
ZIG_LOCAL_CACHE_DIR=.zig-cache/table-fallback-local zig fmt --check aot/blind/table-fallback-v1
/home/bart/Projects/cli-number-v1-trial-runs/gate1-vm/mahina fmt --check aot/blind/table-fallback-v1 aot/blind/test_table_fallback.mah
```

## Untimed verification, 2026-12-29

- `zig test` ran three tests for the judge and its imported case plan. The
  isolated callable judge checked 83/83 regions at each of the two seeds.
  Negative controls verified rejection for wrong results, register corruption,
  guarded-stack overflow and a forbidden syscall.
- The pinned tier-0 comparison checked 83/83 full transcripts at each seed,
  including all 524,288 observations at the largest operation count. The
  unchanged replacement control matched at four inputs.
- Fixed-width scratch at one and 8,192 rounds used zero candidate mappings
  and 52 KiB peak RSS in both cases. At 512 owners, one and 128 replacement
  passes each used four mappings, 960 KiB peak mapped space and 576 KiB peak
  RSS. The 511-wave delete stream used no candidate mapping.
- All traced mappings balanced. The shared-error audit returned to the same
  anonymous RSS across 33 samples. Injected allocation failures in dynamic,
  owned and shared scopes each released their one successful mapping.
  A maximum-live session of 524,288 distinct writes used 11 mappings,
  65,760 KiB peak candidate mappings and 98,304 KiB peak RSS including the
  audit inputs and outputs.
- The reference object has 2,771 bytes of `.text`, 8 bytes of `.rodata` and
  zero `.bss`. The stripped standalone ELF is 3,960 bytes. The timing report
  reducer was checked with synthetic inputs.

Evidence is in `/home/bart/Projects/table-fallback-v1-trial-runs/` under
`checks.pgsWuuf6/` for the functional run and seed 1, and
`checks.2jDKgbvy/parity-max-seed/` for seed 4294967295 (same reference and
judge).

Functional verification and syscall audits precede Gate 1 timing. `process.mah
measure <fresh-root-containing-native-and-judge> <seed> <cpu>` collects 13
callable samples per region and rotates three warm and three verified-cold
whole-process samples for the reference, pinned tier-0 and pinned JIT. It also
captures syscall counts and ELF sizes. `report.mah <root> <regions.tsv>` requires
all 83 parity rows before reducing those samples. The sealed Phase 2B compiler
comparison belongs in steering's timed run once its binary is available. The
local functional checks do not supply timing, a freeze, a source-transfer
witness, or an optimality bound.

## Proposed shared wiring

The packet uses the shared operator's usual callable score protocol. These
edits are for steering after clearing the shared build and timing lane.

### `build.zig` and `justfile`

Add `"table-fallback-v1"` immediately after `"call-closure-v1"` in the
`trial-judge-test` ID tuple. That loop creates both the tested module and the
installed `trial-table-fallback-v1.o`, with the existing `ring_common` and
`jit_unwind` imports. Add this command after `test_call_closure.mah` in
`trial-test`.

```just
    ./zig-out/bin/mahina aot/blind/test_table_fallback.mah
```

### `aot/blind/workloads.mah`

Register immediately after `call-closure-v1`. Keep `local_only = true` for
the local Gate 1 run. Steering must independently approve invitations after
the freeze and supply the route policy at that point.

```lua
specs["table-fallback-v1"] = {
    packet = root .. "table-fallback-v1",
    header = "table.h",
    local_only = true,
    mask_agy = true,
    dense_routes = true,
    rejection_feedback = true,
    freestanding_flags = true,
    strict_fp = true,
    hashes = {
        ["TASK.md"] = "116d86e57d8fc6e91371a38e7a991e6c13fc856caba865d4910ee23df890ec60",
        ["table.h"] = "6b9add20d4fb59799056d9ed6db6d09e0c13b7623342145f76d98b69cc7b96bb",
    },
    reference = root .. "table-fallback-v1/reference/entry.S",
    judge = root .. "table-fallback-v1/judge.zig",
    object = ".zig-cache/trial-table-fallback-v1.o",
    exports = { "table_dynamic_ops", "table_lifetime_reclaim" },
    sizes = { 1 },
    unit = "session",
    archive = "table-fallback-v1-trial-runs",
    coverage = require("aot.blind.table-fallback-v1.scripts").coverage,
}
```

### `aot/blind/sandbox.mah`

In `prepare`, set `local table_fallback = spec.id == "table-fallback-v1"`
immediately before `gccFlags`. Add the following flags before copying
`gccFlags` into the compile command. Keep `-nostdlib` on the entrant compile
command and standalone link only, since the trusted Zig judge links with libc.

```lua
        if table_fallback then
            append(gccFlags, { "-fno-pie", "-no-pie", "-ffreestanding" })
        end
        local compile = { gcc }
        append(compile, gccFlags)
        if table_fallback then
            compile[#compile + 1] = "-nostdlib"
        end
        append(compile, { "-c", "/" .. name, "-o", "/product" })
```

In the budget block add `or table_fallback` to the outer `if` and to each of
the `max_code` and `max_data` expressions alongside `call_closure`. Leave the
existing writable-data predicate unchanged so table fallback has a zero-byte
writable static budget. Insert this branch at the top of `standalone`.

```lua
            if table_fallback then
                assert(not descriptor, "table input is supplied at runtime")
                sandbox({
                    gcc, "-static", "-nostdlib", "-s", "-fno-pie", "-no-pie",
                    "-Wl,-z,noexecstack,-z,noseparate-code", "/caller.S", "/entry.o", "-o", "/product",
                }, { ["caller.S"] = spec.packet .. "/caller.S", ["entry.o"] = obj }, true, output)
                return
            end
```

The isolated packet test does not call shared `sandbox.with_scratch`, which
uses a host `/tmp` directory. Use the local timed reference runner if the
current scratch-path restriction remains active after wiring, or scope the
shared sandbox's scratch root for this cohort before invoking its operator.
