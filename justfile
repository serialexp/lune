# mahina — task runner. Thin wrappers over `zig build`; see CLAUDE.md for the
# rules these encode. Run `just` with no args to list recipes.

_default:
    @just --list

# Build the CLI (debug).
build:
    zig build

# Build the browser VM consumed by the visualiser and its protocol tests.
wasm:
    zig build wasm

# Build the optimized CLI (ReleaseFast) — the binary benchmarks must use.
release:
    zig build -Doptimize=ReleaseFast

# Run the unit-test gate. Depends on `build` so it also refreshes
# zig-out/bin/mahina (Debug) — otherwise a test-only run leaves the installed CLI
# stale and you debug a binary that predates your changes (costs a few seconds,
# saves a debugging detour).
test: build check-jit-boundaries aot-arch-gate fmt-check check-release-lib
    ./zig-out/bin/mahina tools/test_json.mah
    zig build test

# The ReleaseFast library must build. `src/asm/offsets_x64.inc` has a block of
# offsets per runtime-safety mode and a build checks only its own, so a Debug
# gate never sees drift in the ReleaseFast block (it sat 24 bytes stale and
# the release library did not build). Installed under zig-out/release-lib so
# it never replaces a Debug zig-out/lib.
check-release-lib:
    zig build lib -Doptimize=ReleaseFast --prefix zig-out/release-lib

# The repo's own mahina sources are in the one standard style (doc 83 §9).
# Fix with `just fmt`.
fmt-check: build
    ./zig-out/bin/mahina fmt --check bench tests viz src tools aot

# Format the repo's mahina sources in place.
fmt: build
    ./zig-out/bin/mahina fmt bench tests viz src tools aot

# Enforce the implemented JIT dependency boundaries, including scanner tests.
check-jit-boundaries:
    python3 -m unittest discover -s tools -p test_jit_boundaries.py
    python3 tools/check-jit-boundaries.py

# Run the CLI (debug):  just run -- script.lua [args...]
run *args:
    zig build run -- {{args}}

# NB: leaves zig-out/bin/mahina as DEBUG — re-run `just release`/`just bench`
# before timing anything afterward.
# Hard-fail on Zig toolchain drift (CI).
check-version:
    zig build -Denforce-zig-version=true

# Doc 60 §6.3 build acceptance for the hand-written host-call entry (Linux
# x86-64): per-object visibility, -z text shared/PIE links, the tail call, and
# DWARF + frame-pointer unwinding walks in gdb. Needs cc, gdb and binutils.
hostcall-acceptance optimize="ReleaseFast":
    bash tools/hostcall-acceptance.sh {{optimize}}

# Args pass through to bench/run.py: just bench --filter str / --reps 7 / --no-luajit
# Run the benchmark suite (rebuilds ReleaseFast first, so never a stale Debug binary).
bench *args: release
    python3 bench/run.py {{args}}

# Frozen-output gate: every benchmark's stdout must match the digests committed
# in bench/refs/. This is the half `bench/run.py` cannot do — it proves the tiers
# agree with each OTHER, which a change that moves all three identically still
# passes. Builds ReleaseFast first because the refs were generated that way.
#
# TWO LEGS. The corpus is run under the ReleaseFast binary the refs describe AND
# under a safety-checked Debug build (installed to its own prefix, since both
# would otherwise be zig-out/bin/mahina). The Debug leg is not redundant: it is the
# only thing that exercises `std.debug.assert` and the `@enumFromInt` safety
# check across all 84 configurations, and it is what finally caught two
# memory-safety bugs that ReleaseFast had been sailing through. Both legs gate
# against the same refs — they must agree.
# Regenerate deliberately (and say why in the commit): just hashgate --generate
hashgate *args: release
    zig build --prefix zig-out-debug
    python3 tools/hashgate.py --also-mahina zig-out-debug/bin/mahina {{args}}

# Args pass through: just fuzz 0-9999 --shape glue / --variants
# Random programs that must print the same on every tier (tools/fuzz_jit.py), under
# ReleaseFast, Debug, and ReleaseSafe CLIs. Deliberate, not part of `just test`;
# run it after a change to the recorder or an executor.
fuzz *args: release
    zig build --prefix zig-out-debug
    zig build -Doptimize=ReleaseSafe --prefix zig-out-safe
    python3 -m unittest discover -s tools -p test_fuzz_jit.py
    python3 tools/fuzz_jit.py --also-mahina zig-out-debug/bin/mahina --also-mahina zig-out-safe/bin/mahina {{args}}

# Args pass through: just glue-census --filter loop_ring / --tsv out.tsv
# Doc 87 Phase 0: what tier 0 does between one loop's trace and the next, for
# every bench row (tools/glue-census.py). Runs against the ReleaseFast CLI.
glue-census *args: release
    python3 tools/glue-census.py zig-out/bin/mahina {{args}}

# Copy this tree to DEST for an A/B shadow build (baseline binaries), stripping
# .zig-cache/zig-out so the shadow build can never reuse THIS tree's artifacts.
# A copied cache once made the "pre" baseline a post-source binary and burned an
# hour on a phantom regression (CURRENT_TASK LATEST-69). After this, restore the
# baseline sources in DEST (`git show HEAD:<file> > <file>`), build there, and
# verify the binary is really the baseline: `nm DEST/zig-out/bin/mahina | grep
# <new-symbol>` must come up empty. The caches are never copied at all (the
# local .zig-cache runs to tens of GB; copy-then-delete once filled /tmp).
# DEST belongs under ~/Projects (e.g. ~/Projects/lune-shadow-<name>), never
# /tmp: /tmp is memory-backed and a full one crashes the machine.
shadow dest:
    @case "{{dest}}" in ""|/|.|./|..|../|"$HOME"|"$HOME"/) echo "shadow: refusing destination '{{dest}}'" >&2; exit 1;; esac
    rm -rf "{{dest}}"
    rsync -a --exclude /.zig-cache --exclude /zig-out ./ "{{dest}}"/

# Build the embedding static library + header (doc 59): libmahina.a + mahina.h
# into zig-out/lib + zig-out/include.
lib:
    zig build lib

# The vendor bundle (tools/mahina-bundle.sh): stripped, PIC libmahina archives
# for every supported Rust target, keyed by Rust triple, plus mahina.h, the
# Rust binding crates, LUNE_COMMIT/ZIG_VERSION and SHA256SUMS. Downstream
# links it with MAHINA_PREBUILT_ROOT=<out>/lib and needs no zig.
bundle out="zig-out/mahina-bundle":
    bash tools/mahina-bundle.sh "{{out}}"

# Smoke-check a bundle the way a consumer uses it (tools/bundle-smoke.sh): a
# minimal Rust crate on its rust/mahina, MAHINA_PREBUILT_ROOT, no zig on PATH,
# one VM lifecycle per target (native, qemu-aarch64, wine), plus the
# musl-archive-in-gnu-binary and PIC relocation checks. Deliberate, not part
# of `just test`: it needs cross linkers and runners (missing ones are SKIPs).
bundle-smoke bundle="zig-out/mahina-bundle" *targets:
    bash tools/bundle-smoke.sh "{{bundle}}" {{targets}}

# The CLI release (tools/mahina-cli.sh): a stripped ReleaseFast `mahina` per
# platform (Linux, macOS, Windows; x86-64 and arm64) with the trace visualiser
# embedded for `mahina viz`, as tar.gz/zip archives plus SHA256SUMS. Needs
# node and pnpm for the web UI.
cli out="zig-out/mahina-cli":
    bash tools/mahina-cli.sh "{{out}}"

# Smoke-check CLI archives the way a user runs them (tools/cli-smoke.sh):
# scripts, `mahina viz` serving the page, wasm and a trace, and POST /run.
# Platforms other than the host's are SKIPs. Then install.sh against the same
# archives, served like a release (tools/install-smoke.sh).
cli-smoke cli="zig-out/mahina-cli" *platforms:
    bash tools/cli-smoke.sh "{{cli}}" {{platforms}}
    bash tools/install-smoke.sh "{{cli}}"

# The embedding gate (doc 59 E4): the Zig test gate plus the Rust workspace
# under embed/rust (whose build.rs runs `zig build lib` itself, so this also
# proves the cargo→zig build path end to end).
embed-test: test
    cd embed/rust && cargo test

# The embedding boundary benchmark (doc 59 E5). Deliberate, not a gate:
# identical C host programs drive the same guest code through mahina's C ABI,
# LuaJIT and Lua 5.4, with checksum parity + ns/op ratios (bench/embed/README).
embed-bench *args:
    python3 bench/embed/run.py {{args}}

# The Rust safe-crate view of the same boundary: the cargo example measures
# the mahina crate (C ABI + auto-ref safe layer). Compare against the mahina
# column of `just embed-bench` to isolate the safe-layer overhead.
embed-bench-rust:
    cd embed/rust && cargo run --release --example boundary_bench

# Regenerate src/gen/unicode_case.zig from the vendored UCD (design doc 06, S-C).
# Pure + offline; only needed when re-vendoring a new pinned Unicode version.
gen-unicode:
    python3 tools/gen_unicode_case.py --version 16.0.0 --ucd vendor/ucd/16.0.0/UnicodeData.txt --out src/gen/unicode_case.zig

# Isolated packed-buffer reference. Build and run on the same x86-64 Linux host.
aot-test: aot-arch-gate
    zig build aot-test --summary all

aot-build:
    mkdir -p .zig-cache
    zig build-exe -lc -O ReleaseFast -mcpu=native --dep jit_unwind -Mroot=aot.zig -Mjit_unwind=src/jit_unwind.zig -femit-bin=.zig-cache/small-array

# Emit instruction bytes, setup times and interleaved samples to stderr.
aot-bench cpu="0": aot-build
    taskset -c {{cpu}} .zig-cache/small-array
# Manual, one fresh paid request. Explicit cohort; never pick a default packet.
trial-claude workload: build
    ./zig-out/bin/mahina aot/blind/operator.mah invite {{quote(workload)}} claude

trial-agy workload: build
    ./zig-out/bin/mahina aot/blind/operator.mah invite {{quote(workload)}} agy

trial-grok workload: build
    ./zig-out/bin/mahina aot/blind/operator.mah invite {{quote(workload)}} grok

trial-codex workload: build
    ./zig-out/bin/mahina aot/blind/operator.mah invite {{quote(workload)}} codex

# One fresh Antigravity ACP attempt after the print-mode denial.
trial-agy-acp workload: build
    ./zig-out/bin/mahina aot/blind/operator.mah agy-acp {{quote(workload)}}

# One post-fix paid attempt per previously failed sieve-v2 route.
trial-post-fix workload provider: build
    ./zig-out/bin/mahina aot/blind/operator.mah post-fix {{quote(workload)}} {{quote(provider)}}

# One explicitly authorized replacement, never overwrite the failed attempt.
trial-codex-replacement workload: build
    ./zig-out/bin/mahina aot/blind/operator.mah replace-codex {{quote(workload)}}

# Separate paid request, after both blind rounds and manual manifest review.
trial-synthesize workload: build
    ./zig-out/bin/mahina aot/blind/operator.mah synthesize {{quote(workload)}}

trial-revise workload provider: build
    ./zig-out/bin/mahina aot/blind/operator.mah revise {{quote(workload)}} {{quote(provider)}}

# Pin a manually audited first-round source in its provider's private directory.
trial-pin workload provider file sha256: build
    ./zig-out/bin/mahina aot/blind/operator.mah pin {{quote(workload)}} {{quote(provider)}} {{quote(file)}} {{quote(sha256)}}

trial-reject workload provider category sha256: build
    ./zig-out/bin/mahina aot/blind/operator.mah reject {{quote(workload)}} {{quote(provider)}} {{quote(category)}} {{quote(sha256)}}

trial-export workload target: build
    ./zig-out/bin/mahina aot/blind/operator.mah export {{quote(workload)}} {{quote(target)}}

# Trusted code only. Submitted source never enters this build.
trial-tools: _trial-tools

trial-judge-test:
    zig build trial-judge-test -Dcpu=x86_64_v3 --summary all

_trial-tools: build
    zig build trial-tools -Dcpu=x86_64_v3 --prefix .zig-cache

trial-score workload source report model provenance seed cpu="3": _trial-tools
    @./zig-out/bin/mahina aot/blind/operator.mah score {{quote(workload)}} {{quote(cpu)}} {{quote(seed)}} {{quote(report)}} {{quote(source)}} {{quote(model)}} {{quote(provenance)}}

trial-pair workload old new report seed cpu="3" pairs="16": _trial-tools
    @./zig-out/bin/mahina aot/blind/operator.mah pair {{quote(workload)}} {{quote(cpu)}} {{quote(seed)}} {{quote(report)}} {{quote(old)}} {{quote(new)}} {{quote(pairs)}}

# Only mocks and local controls; no provider CLI calls.
trial-test: _trial-tools
    zig build trial-judge-test pi-bounds -Dcpu=x86_64_v3 --summary all
    ./zig-out/bin/mahina aot/blind/test_providers.mah
    ./zig-out/bin/mahina aot/blind/test_workflow.mah
    FAKE_TRIAL_CANARY=prior-result ./zig-out/bin/mahina aot/blind/test_sandbox.mah
    ./zig-out/bin/mahina aot/blind/test_pi.mah
    ./zig-out/bin/mahina aot/blind/test_proof.mah
    ./zig-out/bin/mahina aot/blind/test_ring.mah
    ./zig-out/bin/mahina aot/blind/test_sieve.mah
    ./zig-out/bin/mahina aot/blind/test_text.mah
    ./zig-out/bin/mahina aot/blind/test_objects.mah
    zig test aot/bounds/sieve/search.zig
    ./zig-out/bin/mahina aot/blind/test_lab.mah
    ./zig-out/bin/mahina aot/blind/test_lab.mah deny
    ./zig-out/bin/mahina aot/blind/test_lab_revision.mah
    ./zig-out/bin/mahina aot/blind/test_codec.mah
    ./zig-out/bin/mahina aot/blind/test_dense.mah
    ./zig-out/bin/mahina aot/blind/test_dense_alloc.mah
    ./zig-out/bin/mahina aot/blind/test_record_shape.mah
    ./zig-out/bin/mahina aot/blind/test_call_closure.mah
    ./zig-out/bin/mahina aot/blind/test_table_fallback.mah
    ./zig-out/bin/mahina aot/blind/test_cross_call_loop.mah
    ./zig-out/bin/mahina aot/blind/test_unified_pipeline.mah
    ./zig-out/bin/mahina aot/blind/test_cli_print.mah
    ./zig-out/bin/mahina aot/blind/test_cli_print_v2.mah
    ./zig-out/bin/mahina aot/blind/test_cli_startup.mah
    ./zig-out/bin/mahina aot/blind/test_cli_number.mah
    ./zig-out/bin/mahina aot/blind/test_int_arith.mah

# Enumerate the bounded ring grammar and judge each standalone witness.
trial-ring-bounds output: _trial-tools
    zig build ring-bounds -Dcpu=x86_64_v3 --summary all
    ./zig-out/bin/mahina aot/bounds/ring/witnesses.mah {{quote(output)}}

# Full-domain ring grammar, independent generator and sandboxed controls.
trial-ring-full output: _trial-tools
    zig build ring-full -Dcpu=x86_64_v3 --summary all
    ./zig-out/bin/mahina aot/bounds/ring/full.mah {{quote(output)}}

# Full-domain work profile and four-tag cutoff certificate.
trial-sieve-bounds:
    zig run aot/bounds/sieve/search.zig -O ReleaseSafe

# Pi-specific full-domain certificate; independent of the codec grammar.
trial-pi-bounds:
    zig build pi-bounds -Dcpu=x86_64_v3 --summary all

# Local bounded search and real native witnesses; no provider calls.
trial-bounds:
    python3 -B aot/bounds/search.py
    python3 -B -m unittest discover -s aot/bounds -v

# Offline native-cost study. Reports are exclusive-create; no host policy changes.
cost-clock report cpu="3" attempts="48" wait="0":
    python3 -B aot/cost/qualify.py {{quote(report)}} --cpu {{quote(cpu)}} --attempts {{quote(attempts)}} --wait-idle {{quote(wait)}}

cost-verify root="../codec-trial-runs":
    python3 -B aot/cost/corpus.py verify {{quote(root)}} {{quote(root)}}/p0-v1 aot/cost/corpus.json

cost-test: aot-source-test
    python3 -B -m unittest discover -s aot/cost -v

# Build and validate the public training image; no calibration or holdout access.
cost-probes directory:
    /usr/bin/python3 -B aot/cost/probes.py {{quote(directory)}}

# Collect the public P1 pairs without admitting a cycle profile.
cost-timed directory cpu="3":
    /usr/bin/python3 -B aot/cost/timed.py {{quote(directory)}} --cpu {{quote(cpu)}}

# Separate diagnostics; leave the preregistered public pairs alone.
cost-interactions directory cpu="3":
    /usr/bin/python3 -B aot/cost/timed.py {{quote(directory)}} --image interactions --cpu {{quote(cpu)}}

# Register-only flag, partial-write and division diagnostics.
cost-operands directory cpu="3":
    /usr/bin/python3 -B aot/cost/timed.py {{quote(directory)}} --image operands --cpu {{quote(cpu)}}

# Explicit, temporary whole-core reservation on the 9900X. Run as the owner.
cost-isolated directory:
    /usr/bin/python3 -B aot/cost/isolated.py {{quote(directory)}}

# Replay the committed isolated evidence without running archived code.
cost-evidence archive="../codec-trial-runs/isolated-ryzen-v1":
    /usr/bin/python3 -B aot/cost/evidence.py {{quote(archive)}}

# Generate a create-only training profile after replaying the frozen archive.
cost-profile output archive="../codec-trial-runs/isolated-ryzen-v1":
    /usr/bin/python3 -B aot/cost/measured.py {{quote(archive)}} {{quote(output)}}

# Conditional training constraints, not a finite-window predictor.
cost-calibrate output profile="../codec-trial-runs/ryzen-measured-v1.json":
    /usr/bin/python3 -B aot/cost/calibrate.py {{quote(profile)}} {{quote(output)}}
# Only previously judged linked listings; never read holdout material.
cost-graphs output root="../codec-trial-runs/p0-v1":
    /usr/bin/python3 -B aot/cost/smallarray.py {{quote(root)}} {{quote(output)}}

# Replay isolated subloops against the known mixed graphs, not candidate timings.
cost-mixed output root="../codec-trial-runs":
    /usr/bin/python3 -B aot/cost/mixed.py {{quote(root)}} {{quote(output)}}
# Paired reader spacing, overlap and operand-readiness contrasts.
cost-readers output root="../codec-trial-runs/isolated-readers-v1":
    /usr/bin/python3 -B aot/cost/reader_results.py {{quote(root)}} {{quote(output)}}

# Fixed-layout consumer cuts against the separated packed path.
cost-consumers output root="../codec-trial-runs/isolated-consumers-v1":
    /usr/bin/python3 -B aot/cost/reader_results.py --consumers {{quote(root)}} {{quote(output)}}

# Fixed-work dependency depth with paired source and branch controls.
cost-depth output root="../codec-trial-runs/isolated-depth-v1":
    /usr/bin/python3 -B aot/cost/reader_results.py --depth {{quote(root)}} {{quote(output)}}

# Compare overlapping vector depth slopes with register recurrence costs.
cost-vector-depth output root="../codec-trial-runs/isolated-vector-depth-v1":
    /usr/bin/python3 -B aot/cost/vector_results.py {{quote(root)}} {{quote(output)}}

# Test composition of serialized costs on a fixed add/multiply opcode stream.
cost-composition output root="../codec-trial-runs":
    /usr/bin/python3 -B aot/cost/composition_results.py {{quote(root)}} {{quote(output)}}

# Vary only the dependent slots within the fixed alternating opcode stream.
cost-slots output root="../codec-trial-runs/isolated-slot-paths-v1":
    /usr/bin/python3 -B aot/cost/reader_results.py --slots {{quote(root)}} {{quote(output)}}

# Change one interior dependency at a time and retain both endpoints.
cost-interior output root="../codec-trial-runs/isolated-interior-v1":
    /usr/bin/python3 -B aot/cost/reader_results.py --interior {{quote(root)}} {{quote(output)}}

# Translate interior pairs and break adjacency under two fixed neighbours.
cost-spacing output root="../codec-trial-runs/isolated-spacing-v1":
    /usr/bin/python3 -B aot/cost/reader_results.py --spacing {{quote(root)}} {{quote(output)}}

# Reverse both arms for direct MAMAA endpoint and penultimate-slot moves.
cost-endpoints output root="../codec-trial-runs/isolated-endpoints-v1":
    /usr/bin/python3 -B aot/cost/reader_results.py --endpoints {{quote(root)}} {{quote(output)}}

# Translate the chain and sweep both multiply-to-add distances in 18 slots.
cost-distance output root="../codec-trial-runs/isolated-distance-v1":
    /usr/bin/python3 -B aot/cost/reader_results.py --distance {{quote(root)}} {{quote(output)}}

# Replay the placement grid and mechanism controls into two fresh reports.
cost-crossed prefix root="../codec-trial-runs/isolated-crossed-v1":
    /usr/bin/python3 -B aot/cost/reader_results.py --crossed {{quote(root)}}/crossed-v1 {{quote(prefix)}}-grid.json
    /usr/bin/python3 -B aot/cost/reader_results.py --interventions {{quote(root)}}/interventions-v1 {{quote(prefix)}}-controls.json

# Regenerate the frozen predictions and score all pairs of full-loop replicas.
cost-roundtrip output root="../codec-trial-runs":
    /usr/bin/python3 -B aot/cost/roundtrip_results.py {{quote(root)}} {{quote(output)}}

# Independent assembly oracle only. Neither compiler nor runtime invokes it.
aot-witness output model="dependency":
    /usr/bin/python3 -B aot/cost/optimize.py {{quote(output)}} --model {{quote(model)}}

# Typed plan -> executable x86-64 image, independent of the assembly witness.
aot-direct-build:
    zig build aot-tools --prefix .zig-cache

# Compile one whole script to a sibling executable. No workload selector.
aot-compile script: aot-direct-build
    .zig-cache/aot-compile {{quote(script)}}

# Strict end-to-end gate, independent of the historical kernel witnesses.
aot-whole-check: build aot-parity-build
    ./zig-out/bin/mahina aot/whole/coverage.mah

# Release whole-process medians; report in a new file, no timing assertions.
aot-whole-bench report cpu="3": release aot-parity-build
    taskset -c {{quote(cpu)}} ./zig-out/bin/mahina aot/whole/measure.mah {{quote(report)}} {{quote(cpu)}}

# Compare publication cost and exact images against a saved compiler.
aot-compare-compile baseline directory reps="11" cpu="3": release aot-direct-build
    taskset -c {{quote(cpu)}} ./zig-out/bin/mahina aot/whole/compare.mah {{quote(baseline)}} {{quote(directory)}} {{quote(reps)}}

# Trusted programs only. Compare output, status and per-pass costs.
aot-check-directory directory reps="3" cpu="3": release aot-direct-build
    taskset -c {{quote(cpu)}} ./zig-out/bin/mahina aot/whole/check.mah {{quote(directory)}} {{quote(reps)}}

aot-select output model="dependency": aot-direct-build
    .zig-cache/aot-witnesses audit {{quote(model)}} {{quote(output)}}

alias aot-direct := aot-select

aot-direct-check output: aot-direct-build
    /usr/bin/python3 -B aot/cost/optimize.py {{quote(output)}} --model both --direct .zig-cache/aot-witnesses --compare

aot-direct-bench output cpu="3": aot-direct-build
    /usr/bin/python3 -B aot/cost/direct_bench.py {{quote(output)}} {{quote(cpu)}}

aot-parity-build:
    zig build aot-parity --prefix .zig-cache

# Check the checker before executing any of it. The initial ledger is read
# from the same commit, never from an editable allowlist or count.
aot-trial-gate:
    git --no-replace-objects diff --quiet --no-ext-diff b04ba1ca932300239287c8148f386e77ef2ced92 -- ':(glob)aot/trials/*.mah' aot/trials/inventory.zig aot/trials/images.tsv || { echo 'TRIAL CHECKER EDITED or seal unavailable; stop for review' >&2; exit 1; }
    ./zig-out/bin/mahina aot/trials/gate.mah b04ba1ca932300239287c8148f386e77ef2ced92
    zig test aot/trials/inventory.zig
    ./zig-out/bin/mahina aot/trials/test.mah

# External AST architectural gate for the unified AOT pipeline (doc 94).
aot-arch-gate dir="aot/whole":
    zig test aot/check/arch_gate.zig
    zig run aot/check/arch_gate.zig -- {{quote(dir)}}

# Shared differential fuzzer Stage 1 (Zig generator + Mahina 3-way runner).
aot-fuzz *args: build
    zig build-exe tools/fuzz_gen.zig -O ReleaseFast -femit-bin=.zig-cache/fuzz-gen
    ./zig-out/bin/mahina tools/fuzz.mah {{args}}

# Canonical fail-closed pre-seal gate (SKILL.md §5B Stage 4, doc 94).
aot-preseal-check cohort *args: build
    ./zig-out/bin/mahina aot/check/preseal.mah {{quote(cohort)}} {{args}}

aot-source-test: build aot-parity-build aot-trial-gate
    ./zig-out/bin/mahina aot/cost/test_source.mah

aot-source source rounds output model="both": aot-direct-build
    .zig-cache/aot-witnesses source {{quote(model)}} {{quote(source)}} {{quote(rounds)}} {{quote(output)}}

aot-run source rounds model="dependency": aot-direct-build
    .zig-cache/aot-witnesses run {{quote(model)}} {{quote(source)}} {{quote(rounds)}}

# Callable-only specialization. The explicit limit is a checked contract.
aot-grid source function limit n image: aot-direct-build
    .zig-cache/aot-witnesses grid {{quote(function)}} {{quote(source)}} {{quote(limit)}} {{quote(n)}} {{quote(image)}}

aot-grid-bench source function limit n cpu="3": aot-direct-build
    taskset -c {{quote(cpu)}} .zig-cache/aot-witnesses grid-bench {{quote(function)}} {{quote(source)}} {{quote(limit)}} {{quote(n)}}

# Controlled stencil swaps against the old source image and full hybrid.
aot-ring-gap output cpu="3" mode="": build
    zig build ring-gap -Dcpu=x86_64_v3
    ./zig-out/bin/mahina aot/cost/ring_gap.mah {{quote(output)}} {{quote(cpu)}} {{quote(mode)}}

# Independent full hybrid vs source image on all 23 ring-v2 regions.
aot-ring-compare output seed cpu="3": build
    zig build ring-compare -Dcpu=x86_64_v3
    ./zig-out/bin/mahina aot/cost/ring_compare.mah {{quote(output)}} {{quote(seed)}} {{quote(cpu)}}

# Extract the count at a fresh-array call; the host supplies the integer limit.
aot-rank source function n image: aot-direct-build
    .zig-cache/aot-witnesses rank-sample {{quote(function)}} {{quote(source)}} {{quote(n)}} {{quote(image)}}

aot-ring source n t image: aot-direct-build
    .zig-cache/aot-witnesses ring-sample {{quote(source)}} {{quote(n)}} {{quote(t)}} {{quote(image)}}

# Freeze the current offline compiler before a shared change. Both paths must be fresh.
aot-baseline directory: build aot-direct-build
    ./zig-out/bin/mahina aot/cost/recheck.mah save {{quote(directory)}}

aot-recheck baseline output cpu="3": build aot-direct-build
    ./zig-out/bin/mahina aot/cost/recheck.mah compare {{quote(baseline)}} {{quote(output)}} {{quote(cpu)}}

# Fresh-process gate 6 samples. Optional saved compiler is A; current is B.
aot-profile output cpu="3" baseline="" workload="leibniz" mode="filtered": build aot-direct-build
    ./zig-out/bin/mahina aot/cost/profile.mah {{quote(output)}} {{quote(cpu)}} {{quote(baseline)}} {{quote(workload)}} {{quote(mode)}}

aot-compile-bench source="bench/small_array.lua" model="both" cpu="3": aot-direct-build
    taskset -c {{quote(cpu)}} .zig-cache/aot-witnesses bench {{quote(model)}} {{quote(source)}}
