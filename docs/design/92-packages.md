# 92 — Packages (`mahina add`, `install`, `publish`) — Design

Status: in progress (Phases 0–4 done; Phases 5–6 outstanding)
Owner: Bart
Last updated: 2026-12-29

The registry's side is `docs/design/mahina-registry.md` in the gothab
repository. (90 and 91 are taken on `experiment/aot`.)

## Implementation status

Tracking the gap between this design and what's on master. Tick items as they
land; move whole phases to Done once everything inside them is checked.

### Done

- [x] **Phase 0 — manifest and lockfile.** `[package]`, `[dependencies]`,
  `[registries]` and `[native]` in `mahina.toml`; the reader moved out of
  `src/lsp/` into `src/pkg/`; in-place dependency editing; reading, writing,
  and inputs-hashing `mahina-packages.lock`; shared manifest corpus in
  `tests/manifest/` (§3, §4).
- [x] **Phase 1 — `require` knows its caller.** Chunk `Proto.owner`,
  `PackageMap` + `PackageReader` (`src/pkg_map.zig`), all four resolution
  rules, `pkg:`/`path:` module keys, ambiguity errors, shown names everywhere,
  CLI + DAP project/lockfile loader (`src/pkg/project.zig`), once-only C/Rust
  embedding API (`mh_set_packages` / `Vm::set_packages`), and trace
  recording/replay (`SnapshotFile` v32, `EffectFile` v14, viz normalizer +
  wasm) (§5.1–§5.5).
- [x] **Phase 2 — the language server.** Shared resolver (`src/pkg_resolve.zig`)
  used by both runtime and LSP; single runtime built-in list (including `json`);
  per-folder cached `PackageMap` with `mahina.toml` / `mahina-packages.lock` /
  path-dep manifest hot-reload; go-to-definition, hover, completion, and
  cross-file exports through dependencies and inside packages; dedicated
  `uninstalled-dependency`, `lockfile-out-of-date`, `ambiguous-require`, and
  `invalid-require-path` diagnostics (§5.6).
- [x] **Phase 3 — version selection** as a pure function over package indexes
  (`src/pkg/select.zig`), implementing 4-step Minimal Version Selection
  (walk, choose, prune, check), order-independent canonical output and error
  chains, post-selection `mahina` check, brute-force property tests, and
  1,000-package / 10,000-version complexity tests (§6).
- [x] **Phase 4 — cache, download, `install`, `add`, `remove`, `update`,
  `show`, `cache verify|clean`** against a local test registry (§7, §8, §12):
  streaming `.tar.gz` validator/unpacker (`src/pkg/archive.zig`, matching all
  14 gothab archive fixtures plus refusing `x.mah` beside `x/init.mah`),
  shared §7 cache (`src/pkg/cache.zig`, atomic temp-then-rename, 0700/0400
  perms, concurrent install race, `verify`, 90-day `clean`, wired into
  `src/pkg/project.zig`), `HTTPS_PROXY` TLS-over-CONNECT (`src/pkg_http.zig`),
  NDJSON index parser (`src/pkg/index.zig`), credentials store (`0600`,
  `src/pkg/credentials.zig`) + guest env stripping (`src/host_system.zig`),
  ETag-cached registry client with `<= 16` concurrency (`src/pkg_registry.zig`),
  and CLI commands (`src/pkg_cli.zig`, `src/main.zig`, `mahina ./add` verified).

- [x] **Phase 5 — `publish`** (§9): `mahina publish [--check]`, deterministic
  packer (`src/pkg_pack.zig`), shared 14-archive fixture corpus
  (`tests/archive/`), CI job-token resolution, no-redirect `PUT`. First real
  publish 2026-12-29: `serialexp/hello-smoke@0.1.1` on gothab.io, then added,
  installed and required anonymously.

### Outstanding
- [ ] **Phase 6 — compiled packages** (§10). Waits for AOT to support
  `require`.
- [ ] **Q1 — TLS (macOS/Windows runtime checks).** Direct HTTPS and
  `HTTPS_PROXY` TLS-over-CONNECT (`src/pkg_http.zig`, `tools/tls_probe.zig`)
  verified on `x86_64-linux`; `aarch64-macos`, `x86_64-macos`, and
  `x86_64-windows` are cross-built only (runtime OS CA checks not yet run; §13).
- [ ] **Q2 — the unit AOT compiles** (§13).
- [ ] **Calls without parentheses** (`f"x"`, `f{...}`), last and optional.
  Packages don't need them; they would only ease porting Lua code (§11).
- [ ] **Defer — data files in packages, offline mirrors, vulnerability
  reports.**

## 1. Why this exists

A mahina program can `require` a file next to it and nothing else. Code shared
between projects is copied. This document is the contract for sharing it: how
a project names what it uses, how `require` finds it, and what the tool may do
to a machine while fetching it.

LuaRocks is not the base for this. Its most used packages are C modules, which
mahina does not load, and many of the pure Lua ones don't parse: of 27 files
from popular libraries tried on 2026-12-28, 13 compiled, and some of those use
functions mahina doesn't have (`string.byte`).

## 2. Goals and non-goals

Goals:

- Every machine with the same lockfile runs the same package source and prints
  the same package names in errors and traces.
- Installing never runs code from a package.
- Running never downloads.
- A program without a `mahina.toml` works as it does today, with two exceptions
  (§5.2: rule 1, and an ambiguous `require` being an error).

Non-goals (v1): C modules; install scripts; a LuaRocks bridge; two versions of
one package in a project; limits on what a package may do (it runs with the
program's own system groups, so §5.2's file rules are about names, not
safety); data files.

## 3. The manifest

`mahina.toml` already configures the language server (doc 74 §7.4). It stays
one file and gains four tables:

```toml
version = 1

[package]                        # only for a project that is published
name = "serialexp/strings"
version = "1.2.0"
mahina = "0.2"                   # oldest mahina it runs on
description = "Splitting, trimming and padding"
license = "MIT"

[dependencies]
time = "std/time@1.0"
csv = "serialexp/csv@2.1"
util = "path:../util"            # a folder on this machine; can't be published

[registries]                     # only for namespaces that aren't on gothab.io
acme = "https://git.acme.dev"

[native]
packages = ["csv"]               # compile these after installing (§10)
```

- The key is the name the code uses; the value says whose package it is and
  the oldest version that will do. A fork is a one-line change.
- A version is `X.Y`, `X.Y.Z` or `X.Y.Z-pre`; `X.Y` means `X.Y.0`.
- Keys and package names are `[a-z][a-z0-9-]{0,63}`. No dots: a dot reaches a
  file inside a package (§5.2).
- A key may not be a built-in module's name (`json`, `string`, …), since the
  built-in would always win. `add` and `install` refuse it.
- `mahina` is the oldest version of mahina the package runs on. If a chosen
  package needs a newer one than is running, `install` fails and names both.
  It doesn't pick an older package instead: the choice must not depend on
  which mahina made it.
- `std/…` always comes from gothab.io; `[registries]` can't move it.
- In an installed package only `[package]` and `[dependencies]` count. The
  other tables are for working on that package itself.
- `mahina add` edits the file in place, keeping comments and order.

The reader is today's TOML subset, made stricter in two places so that every
file it accepts is also valid TOML with the same meaning: a repeated table
header is an error, and strings must be valid UTF-8 without control
characters. An unknown table or key stays an error. gothab reads the same
files, so both sides run one shared set of accepted and refused examples.

*As built (Phase 0):*
- The manifest reader moved from `src/lsp/config.zig` to `src/pkg/manifest.zig`
  (with versions in `src/pkg/version.zig`, in-place editing in
  `src/pkg/manifest_edit.zig`, and the lockfile in `src/pkg/lockfile.zig`).
  Both the CLI and LSP import `src/pkg/manifest.zig`; `src/lsp/config.zig` is
  removed.
- Built-in module names come from `src/stdlib/package.zig`'s
  `builtin_modules` list (`_G`, `package`, `coroutine`, `string`, `table`,
  `math`, `os`, `io`, `json`, `debug`, `proc`, `aio`), shared directly with
  `manifest.zig` and `lockfile.zig`.
- Namespaces (in `[package].name`, `[dependencies]` values, and `[registries]`
  keys) use the same `[a-z][a-z0-9-]{0,63}` rule as keys and package names.
- Versions accept `X.Y`, `X.Y.Z`, and `X.Y.Z-pre` (`X.Y` normalizes to
  `X.Y.0`; pre-release identifiers follow SemVer 2.0.0 without leading zeros
  on numeric identifiers; `+build` metadata is refused everywhere).
- `path:` values in `mahina.toml` are non-empty `/`-separated relative paths
  (no leading `/`, no `\`, no `:`, no control characters). Manifests accept
  unnormalized spellings such as `path:./util`, `path:util/`, or
  `path:a/../util` and normalize them lexically (`util`); a path that
  resolves to `.` (`path:.`, `path:./`, `path:a/..` — the manifest's own
  folder) is refused. When rebasing a path dependency's own `path:` onto the
  project root, a path resolving to `.` (the project root itself) or back to
  that dependency's own folder is refused.
- `[registries]` values have one canonical spelling: lowercase scheme
  (`https://` or `http://`), lowercase hostname or RFC 5952 canonical
  bracketed IPv6 literal, optional non-default port (`:443` on `https` and
  `:80` on `http` are refused with a message giving the canonical spelling),
  and no path, trailing slash, query, fragment, or userinfo. `std` is rejected
  as a `[registries]` key.
- `[native].packages` entries must be unique valid keys declared in
  `[dependencies]` (validated after all tables are parsed so table order does
  not matter).
- In `installed_package` mode, `[package]` with `name`, `version`, and
  `mahina` is required and `path:` dependencies are refused; `[runtime]`,
  `[globals]`, `[diagnostics]`, `[registries]`, and `[native]` are still
  syntax-checked for known keys and types, and their values are ignored.
- Strict TOML 1.0 parity: whole-file UTF-8 validation, raw control characters
  refused in strings and comments (horizontal tab `0x09` allowed per TOML 1.0),
  bare `\r` refused (only `\r\n`), leading zeros on integers refused, single-
  and multi-line string arrays with `#` comments and trailing commas supported,
  and repeated table headers refused. All errors carry 1-based line and column.
- The shared manifest corpus lives in `tests/manifest/` (`index.json`,
  `valid/`, `invalid/`, plus `.gitattributes` preserving exact line endings)
  so gothab's Rust side can copy and run it unchanged.

## 4. The lockfile

`mahina-packages.lock`, committed with the project. Not `mahina.lock`: agent-ui
and gothab already use that name to pin the mahina release itself.

It holds one entry per package, sorted by name: registry origin,
`namespace/name`, version, the archive's SHA-256, the `mahina` it needs, and
its dependencies as short name → package. `require` therefore needs no other
package's manifest.

A `path:` dependency's entry has its folder relative to the project, and its
dependencies, but no hash: its files are meant to change.

The lockfile also holds a hash of the `[dependencies]` and `[registries]` it
was made from, the project's and each path dependency's. That makes a stale
lockfile visible without the network.

The tool writes it and nobody edits it. The same graph gives the same bytes.
A project without dependencies needs none.

*As built (Phase 0):*
- Concrete syntax is a strict standard TOML 1.0 file with format `version = 1`:

```toml
# Generated by mahina. Do not edit.
version = 1
inputs = "<64 lowercase hex SHA-256>"

[[package]]
name = "serialexp/csv"
version = "2.1.4"
registry = "https://gothab.io"
sha256 = "<64 lowercase hex SHA-256>"
mahina = "0.2.0"
[package.deps]
time = "std/time"

[[package]]
path = "../util"
[package.deps]
csv = "serialexp/csv"
```

- Canonical ordering on write: registry entries first sorted by
  `namespace/name` (ASCII byte order), then path entries sorted by `path`
  (ASCII byte order); within each package, `[package.deps]` is emitted only
  when non-empty and sorted by short name (ASCII byte order).
- `version` and `mahina` in registry entries use full canonical form (`X.Y.Z`
  or `X.Y.Z-pre`); `registry` is a canonical origin (`std/...` must use
  `https://gothab.io`); `sha256` is 64 lowercase hex digits. Path entries carry
  only `path` and optional `[package.deps]` (never `sha256`, `version`,
  `registry`, `mahina`, or `name`). Every path in the lockfile (both
  `[[package]].path` and `path:...` dependency targets) must be a normalized
  relative path from the project root (no `.` segments, no trailing `/`, no
  `//`, `..` only at the front, never `.`, and no self-dependency); the
  lockfile reader refuses unnormalized paths. Dependency targets are
  `"namespace/name"` or `"path:..."` (never built-in module names) and must
  refer to a package present in the lockfile.
- `inputs` is the lowercase hex SHA-256 of a domain-separated
  (`mahina-lock-inputs-v1\n`), length-prefixed encoding of the project's and
  each path dependency's sorted `[registries]` and `[dependencies]` (path
  dependencies sorted by relative path; `X.Y` versions normalized to `X.Y.0`),
  so table/key order in manifests does not affect the hash.
- The reader treats the file as untrusted input: bad UTF-8, control
  characters, syntax/schema errors, duplicate entries or keys, invalid hashes,
  or dangling dependency targets return a located error (1-based line and
  column) in linear time and memory without crashing.

## 5. `require`

### 5.1 Owners

Short names only mean something inside one manifest: two packages may both say
`util` and mean different things. So every chunk has an **owner**, the project
or one package, and `require` resolves for the owner of the code that calls
it. Functions compiled by `load`, `loadfile` or `dofile` belong to their
caller's owner. A `require` reached through a builtin (`pcall(require, name)`)
uses the nearest mahina function below it.

The owner is a field of the chunk. It is not read from the chunk name, which
`load` lets a program choose.

*As built (Phase 1):* When `require` is reached with no mahina function on
the active call stack or any enclosing resumer (for example a direct host
`mh_call` of `require`, or a coroutine whose body is a native resumed directly
by the host), the owner defaults to `0` (the project).

### 5.2 Which module a name means

For `require(name)` called from owner O, the first that applies:

1. **`name` ends in `.mah` or `.lua`: a file.** The path is relative to O's
   root, `/` separates folders, and dots are not mapped. `..`, absolute paths
   and `:` are errors.
2. **Built-in modules and `package.preload`**, for every owner. This is how a
   host provides modules. For the project, `package.preload` is checked directly
   only when the name would otherwise match a dependency (rule 2 before rule 3);
   otherwise it stays in `package.searchers` so custom searchers behave as in
   stock Lua. A package has no searchers and checks `package.preload` directly.
3. **The part before the first dot is one of O's dependencies: that
   package.** `require("csv")` is its `init.mah`; `require("csv.write")` its
   `write.mah` or `write/init.mah`. If the package has no such file, that is
   an error naming the package. The search does not go on to O's own files.
4. **For the project: `package.searchers`**, as today, `package.path` and
   custom searchers included. **For a package:** `?.mah` and `?/init.mah`
   under its own root, and nothing else, so a project can't change what a
   package loads. Both `.` and `/` are accepted as folder separators inside a
   package (and in a dependency's submodule tail) with rule 1's refusals and
   normalisation, so `require("sub/x")` and `require("sub.x")` refer to the
   same file and module key.

So a package wins over a file of the same name, and writing the extension
always means the file (Bart, 2026-12-28).

**Ambiguous `require` is an error** (Bart, 2026-12-28). Built-ins, `package.preload`,
and a dependency's short name (rules 2 and 3) still win outright: a file of the
same name next to them is not an ambiguity. Whenever a name is resolved to a
file (a dependency's submodule, a package's own module, or the project's own
modules through the built-in `package.path` searcher — including with a custom
`package.path`), every candidate is checked: none is not-found, one loads that
file, and two or more distinct files raise an error listing every match. For
project and own-package modules the error suggests the explicit rule 1 forms
(e.g. `require("write.mah")` or `require("write/init.mah")`); for a dependency's
submodule the error names the dependency package (since the caller cannot spell
out its files). Two `package.path` templates that normalise to the same path
count as one file, not two. When two or more `package.path` matches mix
absolute and relative paths (for instance `"/repo/?.mah;./?.mah"`), the runtime
resolves relative paths lexically against the host's current working directory
(via the existing `getcwd` effect, matching `os.chdir` and the base used by
file reads) through the same helper the language server uses (`pkg_resolve.canonicalProjectPath`).
If the host cannot supply a working directory (`env` or `files` system group
disabled, embedding without `getcwd`, or wasm), the runtime does not crash or
guess and the ambiguity error stands. Symlinks are never resolved: two paths
that only coincide through a symlink remain distinct and raise an ambiguity
error. Program-supplied searchers keep their order and protocol, and
`package.searchpath` keeps returning the first match.

Both rule 1 (relative to the working directory) and the ambiguity rule also
hold without a manifest. Rule 1 changes `require("a.mah")`, which previously
looked for `a/mah.mah`; the ambiguity rule makes e.g. `m.mah` beside `m.lua`
or `m/init.mah` an error instead of silently picking the first template.
For the first `require` of a project module, the built-in path searcher reads
content only on the first matching candidate (`file_read` effect) and probes
remaining distinct candidates with a boolean existence check (`file_exists`
effect) without reading their contents, so replay reaches the same verdict with
the files gone.

A project's root is the folder of the nearest `mahina.toml`, found by walking
up from the script, or from the working directory for `-e` and the REPL.
`package.path` stays relative to the working directory, as now. `loadfile` and
`dofile` don't change.

### 5.3 One module, one instance

`require` works out which module a name means first, and only then looks in
`package.loaded`. Today it looks up the bare name first, which would hand one
package another's `util`.

- Every file of a registry package, however it was asked for, has the key
  `pkg:<ns>/<name>/<file>` (e.g. `pkg:serialexp/csv/write.mah`). So `csv` in
  one package and `tables` in another give the same table when both mean
  `serialexp/csv`.
- A path dependency's key is `path:<folder>:<file>` (e.g.
  `path:../util:init.mah`), so a path dependency in folder `serialexp/csv` and
  the registry package `serialexp/csv`, or overlapping path folders `../util`
  and `../util/sub`, never share a key. The same file reached through two
  owners is two modules because each owner resolves names differently.
- A package module's loader receives its module key (`pkg:...` or `path:...`)
  as its first argument (`...`), so `local mod = ...; package.loaded[mod] = M`
  and circular requires work just as in a project. Project modules still
  receive the name as written.
- Built-ins and the project's own modules keep the name as written, as today,
  so setting `package.loaded.name` yourself still works. A `:` can't appear in
  a project file's name (rule 1), so the two can't collide.

A module that returns `false`, modules that require each other, and two
coroutines loading one module at once behave as they do today.

*As built (Phase 1 / B1):* Inside a package (owner ≥ 1), Rule 1 normalises
`./` and redundant `//` segments in the relative path so `require("./write.mah")`,
`require("write.mah")`, and `require("write")` map to the same key; for the
project (owner 0), Rule 1 keeps `name` as written in `package.loaded`.
Rules 3 and 4 never peek at `package.loaded` before resolving a multi-candidate
name: they check both `<mapped>.mah` and `<mapped>/init.mah` (reading content on
the first hit and probing the second with `file_exists`), fail if both exist,
and only then look up the winning key in `package.loaded`. To avoid repeat disk
probes or effects on cached calls, the VM remembers each successful
`(owner, name) -> key` mapping off-heap (`Vm.pkg_resolved`, serialized in
`Keyframe.pkg_resolved` v32); failures are not remembered. `Vm.pkg_resolved`
stores only package-owned resolutions (`pkg:` and `path:` keys, whose roots are
fixed in `PackageMap`), never project `package.path` resolutions — so `os.chdir`
can never leave a stale remembered resolution: once a project module is loaded
it stays in `package.loaded[name]` as in stock Lua, and clearing
`package.loaded[name] = nil` after `os.chdir` re-resolves against the new
working directory.

### 5.4 Names in errors and traces

A package's files are shown as `serialexp/csv@2.1.0/write.mah`: as the chunk
name, in syntax errors, in "no file" messages, and as the second result of
`require`. The cache's path never reaches the program. Otherwise an uncaught
error would print the user's home folder, and output would differ between
machines.

*As built (Phase 1):* A path dependency's shown name is its normalised
project-relative folder followed by the file path (e.g. `../util/init.mah`),
matching its `path:` folder prefix so no host-specific absolute path reaches the
program.

### 5.5 Who reads the lockfile

The VM reads no manifest. The CLI builds a **package map** (owners and their
short names) and passes it in with a function that reads a package's file by
its shown name. Only that function knows where the cache is. An embedding host
passes its own, or none, in which case rule 3 never applies.

Recordings need three changes to `schema/trace.json`, each with a version
bump:

- the effect log and the keyframe both carry the package map
- a keyframe's loaded chunk carries its owner; today it is only source and name
- a `require` that is under way in a keyframe carries its resolved key

File contents are already recorded as reads, so a replay needs neither
lockfile nor cache.

*As built (Phase 1 / B1):* `SnapshotFile` is bumped `30 → 32` (`Keyframe.pkg_map`,
`Keyframe.pkg_resolved`, `LoadedChunk.owner`) and `EffectFile` is bumped `12 → 14`
(`EffectFile.pkg_map` placed after `effects` so byte 4 remains `effects.length`,
and `EffectKind.file_exists = 23` for ambiguity existence checks without reading
file contents). An in-flight `.require` activation stores its resolved
`package.loaded` key in register `R5` (`at + 4`) and its caller owner in `R6`
(`at + 5`). On decode/restore, `PkgMap`, `Keyframe.pkg_resolved`, every
`LoadedChunk.owner`, and every restored `.require` activation's state registers,
`loaded_key`, and `caller_owner` are validated before use. The CLI loader (`src/pkg/project.zig`) treats a path dependency
without its own `mahina.toml` as having empty `[dependencies]` and
`[registries]`. The C/Rust embedding API exposes `mh_set_packages` /
`Vm::set_packages` (doc 59 §3.11).

### 5.6 The language server

It resolves with the same function over the same map, so go-to-definition
opens the cached source. A dependency that isn't installed gets its own
diagnostic instead of `unresolved-require`.

Two differences stay. It uses `[runtime].cwd` and `package_path`, which the
CLI ignores, because it can't know where a program will be started. And it
can't see searchers or preloads that a program adds while running.

Its list of built-in modules is a second copy that already lacks `json`; it
takes the runtime's list instead.

*As built (Phase 2):* `src/pkg_resolve.zig` (wasm-clean) is the single source
of truth for `builtin_modules`, §5.2 rule classification (`classify`), candidate
generation (`packageCandidates`, `projectPathCandidates`), ambiguity error
formatting, and `ownerOfFile`. Both `src/stdlib/package.zig` and
`src/lsp/modules.zig` call it directly. `Workspace` builds each folder's
`PackageMap` once from `mahina.toml`, `mahina-packages.lock`, and transitive
path-dependency manifests via `Files`, maps open files (including out-of-tree
path dependencies and cached registry packages) to their innermost `OwnerId`,
and reloads only when `workspace/didChangeWatchedFiles`, `textDocument/didSave`,
or (for non-watching clients) watched-file stamp checks detect a change.
Diagnostic codes: `uninstalled-dependency` and `lockfile-out-of-date` (both
instructing `run \`mahina install\``), `ambiguous-require` (listing all matching
files and suppressing go-to-definition/hover/completion),
`invalid-require-path`, and `unresolved-require`.

## 6. Choosing versions

`"serialexp/csv@2.1"` means at least 2.1.0 and below 3.0.0. Below 1.0 the
second number takes the major's place: `0.3` means at least 0.3.0 and below
0.4.0. Versions that can stand in for each other like that are one **line**.

A request takes the **lowest version that satisfies it**, and a package gets
the highest of what everyone asks for (Go's minimal version selection). A new
release changes nothing until someone asks for it, and no solver is needed.

1. **Walk.** Start from the project's requests. Turn each into a version: the
   lowest on its line that is at least what was asked, and neither withdrawn
   nor a pre-release. Follow that version's requests in turn. Each version is
   visited once, so cycles end.
2. **Choose.** Per package and line, take the highest version visited.
3. **Prune.** Keep only what the project reaches through the chosen versions.
   A request made only by a version that lost no longer counts.
4. **Check.** A package left on two lines is an error that shows the chain
   behind each. So is one `namespace/name` from two registries.

The result doesn't depend on the order of the walk; tests run each graph in
several orders.

- A withdrawn (yanked) version that is already in the lockfile stays valid.
- A pre-release is only taken when a request names it exactly.
- If no version satisfies a request (or a package is missing), the edge adds no
  version during the walk and fails only if it survives pruning, naming the
  chain through the chosen versions. A losing version's stale or withdrawn
  dependency therefore does not block selection. Provider errors, malformed
  indexes, and invalid or missing path dependencies still fail immediately.

A package's dependencies come from the registry it came from, except `std`,
so a project's `[registries]` can't redirect what a dependency meant.

*As built (Phase 3):*
- Implemented as a pure, zero-I/O, `wasm32-freestanding`-clean module in
  `src/pkg/select.zig` (`select` / `selectOwned` over an `IndexProvider`
  callback, plus `lockedFromLockfile`, `SelectedGraph.toLockfileEntries`, and
  post-selection `checkMahinaVersion` covering the project's own manifest,
  every chosen registry package, and every reachable path dependency).
- Each reached `(origin, namespace/name)` index is fetched at most once
  (`Stats.index_fetches <= P`), verified/sorted by SemVer, and indexed into a
  compact `eligible_releases` slice so every release request is an `O(log V)`
  binary search even when thousands of versions are yanked or pre-releases.
  Unvisited versions' dependency lists are never read.
- Walk and Prune run as canonically sorted level-by-level BFS so both the
  selected graph and every error message and requirement chain are independent
  of input slice order (project deps, path deps, package deps, and index
  version order). Overall complexity is `O(V_tot + N log N + E log V_max +
  E log D_max)` time and `O(V_tot + N + E)` memory, verified with countable
  `Stats` proxies on 1,000-package (20,000-version) cyclic/diamond graphs and
  adversarial 10,000-version indexes (`src/pkg/select_test.zig`), alongside
  brute-force reference property tests over 320 random graphs.

## 7. The cache

One per user, `$XDG_CACHE_HOME/mahina/packages/`, laid out as
`<origin>/<namespace>/<name>/<version>-<sha256>/`. (Bart chose a shared cache
over a folder in the project, 2026-12-28.) *As built (Phase 2,
`pkg_resolve.originCacheDirName`):* `<origin>` is encoded injectively as
`<scheme>_<authority>` with `:` replaced by `_` (e.g. `https_gothab.io`,
`https_git.acme.dev_8443`, `http_[__1]_8080`) so it is a single valid folder
name on Linux, macOS, and Windows.

- An archive is hashed while it downloads and unpacked only when the hash
  matches the lockfile (or, for a new entry, the index).
- It unpacks into a temporary folder beside its place and is renamed in, so
  two installs at once can't show each other half a package. Losing the race
  is fine: the contents are the same.
- The client checks the archive against the same path rules and size limits as
  the registry (`mahina-registry.md`, "The archive"), and refuses any archive
  containing `x.mah` beside `x/init.mah`. Another registry may not have checked.
- The folder is readable by its owner only (0700), since it can hold private
  packages. One already downloaded keeps working after access to it ends.
- Files are read-only, which prevents accidents, not tampering: whoever can
  write to the user's cache can already write to their projects. A run trusts
  the cache. `mahina cache verify` compares the unpacked files with the kept
  archive, and the archive with its hash.
- `mahina cache clean` removes packages that no install or run has used for 90
  days. Both touch a stamp file beside the package, at most once a day. A
  program running longer than that can lose a module it hasn't loaded yet.

## 8. Commands

| Command | Does |
|---|---|
| `mahina add csv` / `serialexp/csv@2.1 [--as name]` | adds it to the manifest, then installs |
| `mahina remove name` | drops it, then installs |
| `mahina install` | makes the cache match the lockfile; writes the lockfile when the manifest changed |
| `mahina install --locked` | the same, but fails instead of changing the lockfile (for CI) |
| `mahina update [name]` | raises the manifest's versions to the newest on their line |
| `mahina show name` | version, who needs it, and its folder |
| `mahina publish [--check]` | §9 |
| `mahina cache verify` / `clean` | §7 |

- `mahina add csv` without a namespace means `std/csv`. Without a version it
  writes the newest release in full (`2.1.4`), so that is what you get.
- If the short name is taken by another package, `add` fails and suggests
  `--as`.
- `update` changes the project's own dependencies only. To raise a package
  that only a dependency uses, add it to the manifest.
- A script named like a command is run as `mahina ./add`.

Commands that change a project hold a lock on it. The manifest and then the
lockfile are replaced only after every download succeeded, each by a rename. A
crash between the two leaves a stale lockfile, which the next `install` fixes.
Running a program whose packages are missing or whose lockfile is stale fails
with "run `mahina install`".

**Tokens.** Private packages need one. A token belongs to one origin (scheme,
host and port), and the user says which, never the project:

- `~/.config/mahina/credentials.toml` (mode 0600) lists tokens by origin.
- `MAHINA_TOKEN` is for `MAHINA_TOKEN_ORIGIN`, or gothab.io when that isn't
  set.
- Only `https` origins get one, and never through a redirect to another.
- Both variables are removed from the environment a mahina program sees.
- `SSL_CERT_FILE` (when set and non-empty) selects a custom PEM CA bundle for
  registry and self-update HTTPS requests instead of scanning OS root
  certificates (useful for self-hosted instances behind an internal CA and for
  local/CI HTTPS publish tests).

The network code is CLI-only and lives beside `viz_server.zig` under Rule Z-2,
which gains a second home for `std.http`.

## 9. Publishing

`mahina publish` packs the project and sends one archive. gothab accepts
publishes only from a CI job whose workflow is trusted for that package, so on
a laptop only `--check` is useful: it does everything but send, and lists what
would go in.

A package holds `mahina.toml`, `.mah` files, and a README and licence. **Only
`.mah`**: packages are pure mahina (Bart, 2026-12-28). The exact rules are in
`mahina-registry.md`, "The archive". `publish` also refuses:

- a file that doesn't compile, or isn't formatted (`mahina fmt --check`)
- a `path:` dependency, or one on another registry than its own or `std`
- a missing `init.mah`, `version`, `license` or `mahina`
- an ambiguous module pair (`x.mah` beside `x/init.mah`)

Files git ignores are left out. The archive is a gzip'd tar with fixed times,
owners and order, so the same tree packs to the same bytes with the same
mahina.

## 10. Compiled packages

The interpreter and JIT run every package. A project may ask for some to be
compiled ahead of time once installed. That is the user's choice, never the
author's: only source is published, and nothing prebuilt is downloaded.

- The result goes in the cache, keyed by the source hashes of the package and
  everything it requires, the compiler's build, and the target.
- Compiling runs the mahina compiler, not the package.
- If it fails or the target isn't supported, the source is used and `install`
  says so. A failure never breaks an install.
- Output must be the same as from source: the rule every other tier follows.
- Recording and replay use the source.

AOT today (`experiment/aot`) compiles one whole script to a Linux x86-64
executable and has no `require`. What gets compiled, a package the VM loads or
the whole program with its packages, is Q2.

## 11. Calls without parentheses

Bart, 2026-12-28: supportable "if we really have to". Since packages are pure
mahina, nothing here needs it. If it is added, `f"x"`, `f[[x]]` and `f{...}`
parse as calls and `mahina fmt` always prints `f("x")` and `f({ ... })`, as
doc 83 §3 already decided.

## 12. Scale

Designed for a project with 1,000 packages, for 10,000 versions of one
package, and for 100,000 versions over all the indexes one resolve reads
(about 20 MB before compression).

- **Choosing versions:** each reached package's index is fetched once, at most
  16 at a time, and kept with its ETag, so a second resolve moves almost
  nothing. The walk visits each version reached once.
- **Starting a program:** one read of the manifest and lockfile, one manifest
  per path dependency, one stamp check per package, and one lookup per
  `require`. No folder is scanned. Without a `mahina.toml` it costs the walk
  up to find that out.
- **Unpacking:** streamed; memory doesn't grow with the archive.

Tests count index requests, versions visited, file opens and bytes read. Speed
goes in the benchmark. The first limit past this is reading a package's whole
index to choose one version.

## 13. Questions only building can answer

- **Q1:** does Zig's `std.http` and TLS work against gothab.io and its storage
  host on Linux, macOS and Windows? Settled by a small download before Phase 4.
  If not, the choice of another client goes to Bart.
  *Probe results (2026-12-28, Zig 0.17.0, `src/pkg_http.zig` + `tools/tls_probe.zig`, Debug build):*
  - **Executed on `x86_64-linux` (12/12 direct checks passed, 0 leaks):**
    - Live `gothab.io` v0.2.0 release (`mahina-v0.2.0-x86_64-linux.tar.gz`)
      followed 1 redirect to Cloudflare R2
      (`56fb8981aa9ab6006da6d34943c59f88.eu.r2.cloudflarestorage.com`), streamed
      3,827,996 bytes with matching SHA-256 and 58 KiB peak heap delta;
      `User-Agent: mahina` only (no user/project/contact info).
    - Local TLS cert verification really on: valid cert signed by trusted test
      CA accepted; wrong-hostname cert and untrusted self-signed cert (against
      OS CA bundle) both refused with `error.TlsInitializationFailed`.
    - Redirects and auth: cross-host redirect (`127.0.0.1` → `localhost`)
      worked; `https` → `http` downgrade refused with
      `error.HttpsDowngradeRedirect` without contacting the HTTP target;
      `Authorization: Bearer` sent only on exact matching `https` origin,
      stripped on cross-origin redirect, never sent on plain `http`.
    - Truncation refused with exact errors: `Content-Length` truncation →
      `error.TruncatedBody`; chunked truncation → `error.HttpChunkTruncated`.
    - Timeouts and cleanup (`std.Io.Select` cancellation, 300 ms budget):
      pre-header stall, mid-body stall, TLS handshake stall, and non-accepting
      TCP host (`SYN_SENT`) all returned `error.TimedOut` in 300 ms. Five
      consecutive 150 ms timeouts returned in ≤150 ms with zero fd/thread leaks
      (`/proc/self/fd` 5→5, `/proc/self/task` 12→12).
    - `HTTP_PROXY` routed plain HTTP requests through a local proxy; 16 MiB
      local stream verified SHA-256 with 9 KiB peak heap.
  - **Cross-built only (not executed on target OS):** `aarch64-macos`,
    `x86_64-macos`, and `x86_64-windows` compiled cleanly via `zig build-exe`;
    runtime OS CA bundle loading on macOS and Windows has not yet been run.
  - **`HTTPS_PROXY` TLS-over-CONNECT workaround implemented in `src/pkg_http.zig`
    (resolved 2026-12-28):** Zig 0.17.0's `std.http.Client.connectProxied`
    (`std/http/Client.zig:1526-1627`) returns the raw TCP socket after
    `CONNECT 200` without upgrading to TLS (and falls back to plaintext on
    `CONNECT` failure). `src/pkg_http.zig` now handles `https://` requests over
    `HTTPS_PROXY` directly with `CONNECT` + `std.crypto.tls.Client` verifying
    the target host's certificate against the CA bundle, and treats any failed
    `CONNECT` or TLS handshake as an immediate error (never falling back to
    plaintext). Verified on `x86_64-linux` via `tools/tls_probe.zig` `[13a]`–`[13d]`:
    valid cert + bearer token encrypted over tunnel (zero plaintext/token bytes
    on wire, token received inside TLS); wrong-host cert and untrusted
    self-signed cert (against OS CA bundle) both refused with
    `error.TlsInitializationFailed` and zero plaintext/token leaked; `403`
    `CONNECT` refused with `error.ProxyConnectFailed` and zero plaintext
    fallback.
  - **Remaining Zig 0.17.0 limitation:** bracketed IPv6 literal URLs
    (`http://[::1]:port`) are rejected by `std.Io.net.HostName.fromUri`
    (`std/Io/net/HostName.zig:35-80`, RFC 1123 validation rejects `:`) with
    `error.InvalidHostName` (hostnames resolving to IPv6 work; literal `[::1]`
    URLs do not). macOS and Windows runtime checks remain **not run**
    (cross-built only).
- **Q2:** compile each package to something the VM loads, or the whole program
  with its packages? Settled by measuring calls across the boundary once AOT
  supports `require`.

## 14. Decisions

Bart, 2026-12-28: packages are pure mahina; compiling after install is
optional; short names, with an installed package winning over a file unless
the extension is written; an ambiguous `require` (two or more matching files
when no built-in, preload, or dependency short name matched) is an error rather
than a silent first-match pick; a shared cache; `std` is reserved for system
packages; mahina is its own package type in gothab.

Not asked, decided by claude and open to review: minimal version selection
(§6); one version per package; no fall-through once a package's name matched
(§5.2); custom searchers not applying inside packages (§5.2); the lockfile's
name (§4); `.mah` files only, no data files (§9); requiring formatted source
to publish (§9); `add csv` meaning `std/csv` (§8).

Phase 4 implementation decisions (doc 92 vs gothab `mahina-registry.md`):
- **`x.mah` beside `x/init.mah`:** enforced unconditionally in
  `src/pkg/archive.zig` (`error.ModuleFileDirConflict`, case-insensitive at
  root and subdirectories) per doc 92 §7/§9 even though gothab's `archive.rs`
  does not check it yet.
- **`[package].license` in installed archives:** archive validation uses
  `manifest.Mode.installed_package` (doc 92 §3: `name`, `version`, `mahina`
  required; `license` validated if present, not required at install time so
  third-party registries aren't unnecessarily rejected; publish still requires
  it in Phase 5).
- **Index version shorthand:** `src/pkg/index.zig` requires full `X.Y.Z` for
  row `version` and accepts 2- or 3-part shorthand (`ver.parse`) for `mahina`
  and `deps` values (matching `mahina-registry.md` examples); `mahina add`
  without `@ver` writes full `X.Y.Z` into `mahina.toml`.
- **Credentials & project lock layout:** `credentials.toml` uses `version = 1`
  + `[tokens]` keyed by canonical `https://` origin (mode `0600` on POSIX,
  respecting `$XDG_CONFIG_HOME/mahina/credentials.toml` with
  `~/.config/mahina/credentials.toml` fallback); per-project exclusive OS locks
  live under `$XDG_CACHE_HOME/mahina/locks/<sha256(realpath(root))>.lock`
  (`0700`) so atomic renames of `mahina.toml` / `mahina-packages.lock` never
  break locks or drop untracked files in git trees.
- **Kept archive & stamp placement (§7):** `<ver>-<sha256>.tar.gz` (`0400`) and
  `<ver>-<sha256>.used` (`0600`) sit beside `<ver>-<sha256>/` in
  `<cache_root>/<origin_dir>/<ns>/<name>/`, keeping the unpacked directory pure.

Phase 5 implementation decisions (2026-12-29):

- **Shared archive fixture corpus (`tests/archive/`):** all 14 `.tar.gz`
  fixtures (`accepted/` ×2, `refused/` ×12) copied verbatim from
  `gothab/crates/gothab-packages/tests/fixtures/mahina/archives/` and gated
  by `tests/archive_corpus_test.zig`.
- **Deterministic packer (`src/pkg_pack.zig`):** enforces every §9 and gothab
  archive/manifest rule before uploading — strict 3-part SemVer `[package].version`
  (`raw_version`), non-blank `license`, `<= 256` deps, no `path:` or
  foreign-registry deps (other than own registry or `std`), `git check-ignore
  --stdin -z` with `.gitignore` fallback outside git, regular files only,
  parse+compile check (`vararg_root = true`, `builtin_global_names`) +
  formatter check (`mahina fmt --check`), caps (`2,000` files / `32 MiB`
  unpacked / `4 MiB` packed), fixed ustar headers (`0644`, uid/gid `0`,
  mtime `0`) + single-member `.default` gzip (`mtime = 0`, `os = Unix`),
  self-checked through `archive.validateSlice`.
- **CI-only credential resolution & `PUT` transport (`credentials.resolvePublishToken`,
  `pkg_http.Client.putBytes`, `pkg_registry.publishArchive`):** precedence
  `MAHINA_TOKEN` (bound to `MAHINA_TOKEN_ORIGIN`, default `https://gothab.io`)
  > `GOTHAB_TOKEN` > `GITHUB_TOKEN` (bound to `{GOTHAB_PROTOCOL:-https}://{GOTHAB_HOST}`
  or `GITHUB_SERVER_URL`, refused if neither is set). Never reads PATs from
  `credentials.toml`, refuses non-`https://` or mismatched origins before
  connecting, never follows redirects on `PUT`, treats `201 Created` and
  idempotent `200 OK` as success, and surfaces gothab's JSON `{"message":...}`
  body for every error status (`400`/`401`/`403`/`404`/`409`/`413`/`422`/`503`).

## Review

Codex and Antigravity reviewed both documents on 2026-12-28. Applied here:

- tokens tied to an origin and hidden from programs (§8)
- the walk, prune and check steps, and full versions from `add` (§6, §8)
- resolving before looking in `package.loaded`; where searchers fit (§5.2, §5.3)
- the same package from two registries is an error (§6)
- owners in keyframes and effect logs; no cache path in `require`'s second
  result (§5.4, §5.5)
- path dependencies in the lockfile, and what a crash leaves behind (§4, §8)
- a stricter manifest reader with shared examples (§3)
- cache permissions, verification and clean-up (§7)
- the language server's differences and its built-in list (§5.6)
- a combined limit for a resolve (§12)

Not applied:

- **Confining a package's file access** to its folder as a safety measure.
  Packages run with the program's rights, and `loadfile` and `io` reach the
  same files. §2 now says so.
- **New rules for circular and concurrent loading.** Packages don't change
  them, so they stay as they are.
- **Locking the cache while a program runs**, for the 90-day clean-up. The
  command is run by hand and the case is stated (§7).

## 15. References

- `src/stdlib/package.zig`, `src/pkg/manifest.zig`, `src/pkg/lockfile.zig`,
  `tests/manifest/`, doc 74 §7.4, doc 83 §3.
- `aot/whole/README.md` on `experiment/aot`.
- Go's minimal version selection: https://research.swtch.com/vgo-mvs
