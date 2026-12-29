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
test: build check-jit-boundaries fmt-check test-tools check-release-lib
    zig build test

# The ReleaseFast library must build. `src/asm/offsets_x64.inc` has a block of
# offsets per runtime-safety mode and a build checks only its own, so a Debug
# gate never sees drift in the ReleaseFast block (it sat 24 bytes stale and
# the release library did not build). Installed under zig-out/release-lib so
# it never replaces a Debug zig-out/lib.
check-release-lib:
    zig build lib -Doptimize=ReleaseFast --prefix zig-out/release-lib

# The real installer and update CLI against a local synthetic release (Linux).
self-update-smoke:
    zig build -Doptimize=ReleaseFast -Drelease-self-update=true -Dtest-self-update=true --prefix zig-out/self-update-smoke
    bash tools/self-update-smoke.sh zig-out/self-update-smoke/bin/mahina

# The repo's own mahina sources are in the one standard style (doc 83 §9).
# Fix with `just fmt`.
fmt-check: build
    ./zig-out/bin/mahina fmt --check bench tests viz src tools

# Format the repo's mahina sources in place.
fmt: build
    ./zig-out/bin/mahina fmt bench tests viz src tools

# Unit tests for the mahina-written CLI tools (plain tier-0).
test-tools: build
    ./zig-out/bin/mahina test tools/test_args.mah tools/test_hashgate.mah tools/test_bench_tools.mah tools/test_phase3_tools.mah tools/test_jit_boundaries.mah

# Enforce the implemented JIT dependency boundaries.
check-jit-boundaries: build
    ./zig-out/bin/mahina tools/check-jit-boundaries.mah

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

# Args pass through to bench/run.mah: just bench --filter str / --reps 7 / --no-luajit
# Run the benchmark suite (rebuilds ReleaseFast first, so never a stale Debug binary).
bench *args: release
    ./zig-out/bin/mahina bench/run.mah {{args}}

# Frozen-output gate: every benchmark's stdout must match the digests committed
# in bench/refs/. This is the half `bench/run.mah` cannot do — it proves the tiers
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
    ./zig-out/bin/mahina tools/hashgate.mah --also-mahina zig-out-debug/bin/mahina {{args}}

# Args pass through: just fuzz 0-9999 --shape glue / --variants
# Random programs that must print the same on every tier (tools/fuzz_jit.mah), under
# ReleaseFast, Debug, and ReleaseSafe CLIs. Deliberate, not part of `just test`;
# run it after a change to the recorder or an executor.
fuzz *args: release
    zig build --prefix zig-out-debug
    zig build -Doptimize=ReleaseSafe --prefix zig-out-safe
    ./zig-out/bin/mahina test --timeout 300 tools/test_fuzz_jit.mah
    ./zig-out/bin/mahina tools/fuzz_jit.mah --also-mahina zig-out-debug/bin/mahina --also-mahina zig-out-safe/bin/mahina {{args}}

# Args pass through: just glue-census --filter loop_ring / --tsv out.tsv
# Doc 87 Phase 0: what tier 0 does between one loop's trace and the next, for
# every bench row (tools/glue-census.mah). Runs against the ReleaseFast CLI.
glue-census *args: release
    ./zig-out/bin/mahina tools/glue-census.mah zig-out/bin/mahina {{args}}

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
embed-bench *args: build
    ./zig-out/bin/mahina bench/embed/run.mah {{args}}

# The Rust safe-crate view of the same boundary: the cargo example measures
# the mahina crate (C ABI + auto-ref safe layer). Compare against the mahina
# column of `just embed-bench` to isolate the safe-layer overhead.
embed-bench-rust:
    cd embed/rust && cargo run --release --example boundary_bench

# Regenerate src/gen/unicode_case.zig from the vendored UCD (design doc 06, S-C; doc 96 §1.5).
# Pure + offline; only needed when re-vendoring a new pinned Unicode version.
gen-unicode: build
    ./zig-out/bin/mahina tools/gen_unicode_case.mah --version 16.0.0 --ucd vendor/ucd/16.0.0/UnicodeData.txt --case-folding vendor/ucd/16.0.0/CaseFolding.txt --out src/gen/unicode_case.zig
