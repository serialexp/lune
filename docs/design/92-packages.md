# 92 — Packages (`mahina add`, `install`, `publish`) — Design

Status: draft, reviewed, not yet implemented
Owner: Bart
Last updated: 2026-12-28

The registry's side is `docs/design/mahina-registry.md` in the gothab
repository. (90 and 91 are taken on `experiment/aot`.)

## Implementation status

Tracking the gap between this design and what's on master. Tick items as they
land; move whole phases to Done once everything inside them is checked.

### Done

_(nothing yet)_

### Outstanding

- [ ] **Phase 0 — manifest and lockfile.** `[package]`, `[dependencies]`,
  `[registries]` and `[native]` in `mahina.toml`; the reader moves out of
  `src/lsp/`; reading and writing `mahina-packages.lock` (§3, §4).
- [ ] **Phase 1 — `require` knows its caller.** Owners, extension rule, module
  identity, chunk names, path dependencies; owners and the package map in
  effect logs and keyframes (§5).
- [ ] **Phase 2 — the language server** resolves as `require` does, and takes
  its list of built-in modules from the runtime (§5.6).
- [ ] **Phase 3 — version selection** as a pure function over indexes (§6).
- [ ] **Phase 4 — cache, download, `install`, `add`, `remove`, `update`,
  `show`** against a local test registry (§7, §8).
- [ ] **Phase 5 — `publish`** and the first real package, needing the gothab
  side (§9).
- [ ] **Phase 6 — compiled packages** (§10). Waits for AOT to support
  `require`.
- [ ] **Q1 — TLS.** Whether Zig's own client works against gothab.io and the
  storage host its downloads redirect to (§13).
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
- A program without a `mahina.toml` works as it does today, with one exception
  (§5.2, rule 1).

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

### 5.2 Which module a name means

For `require(name)` called from owner O, the first that applies:

1. **`name` ends in `.mah` or `.lua`: a file.** The path is relative to O's
   root, `/` separates folders, and dots are not mapped. `..`, absolute paths
   and `:` are errors.
2. **Built-in modules and `package.preload`**, for every owner. This is how a
   host provides modules.
3. **The part before the first dot is one of O's dependencies: that
   package.** `require("csv")` is its `init.mah`; `require("csv.write")` its
   `write.mah` or `write/init.mah`. If the package has no such file, that is
   an error naming the package. The search does not go on to O's own files.
4. **For the project: `package.searchers`**, as today, `package.path` and
   custom searchers included. **For a package:** `?.mah` and `?/init.mah`
   under its own root, and nothing else, so a project can't change what a
   package loads.

So a package wins over a file of the same name, and writing the extension
always means the file (Bart, 2026-12-28).

Rule 1 also holds without a manifest, relative to the working directory. It
changes `require("a.mah")`, which today looks for `a/mah.mah`.

A project's root is the folder of the nearest `mahina.toml`, found by walking
up from the script, or from the working directory for `-e` and the REPL.
`package.path` stays relative to the working directory, as now. `loadfile` and
`dofile` don't change.

### 5.3 One module, one instance

`require` works out which module a name means first, and only then looks in
`package.loaded`. Today it looks up the bare name first, which would hand one
package another's `util`.

- Every file of a package, however it was asked for, has the key
  `pkg:serialexp/csv/write.mah`. So `csv` in one package and `tables` in
  another give the same table when both mean `serialexp/csv`.
- A path dependency's key is `pkg:` and its folder relative to the project.
- Built-ins and the project's own modules keep the name as written, as today,
  so setting `package.loaded.name` yourself still works. A `:` can't appear in
  a project file's name (rule 1), so the two can't collide.

A module that returns `false`, modules that require each other, and two
coroutines loading one module at once behave as they do today.

### 5.4 Names in errors and traces

A package's files are shown as `serialexp/csv@2.1.0/write.mah`: as the chunk
name, in syntax errors, in "no file" messages, and as the second result of
`require`. The cache's path never reaches the program. Otherwise an uncaught
error would print the user's home folder, and output would differ between
machines.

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

### 5.6 The language server

It resolves with the same function over the same map, so go-to-definition
opens the cached source. A dependency that isn't installed gets its own
diagnostic instead of `unresolved-require`.

Two differences stay. It uses `[runtime].cwd` and `package_path`, which the
CLI ignores, because it can't know where a program will be started. And it
can't see searchers or preloads that a program adds while running.

Its list of built-in modules is a second copy that already lacks `json`; it
takes the runtime's list instead.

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
- If no version satisfies a request, the error names who asked.

A package's dependencies come from the registry it came from, except `std`,
so a project's `[registries]` can't redirect what a dependency meant.

## 7. The cache

One per user, `$XDG_CACHE_HOME/mahina/packages/`, laid out as
`<origin>/<namespace>/<name>/<version>-<sha256>/`. (Bart chose a shared cache
over a folder in the project, 2026-12-28.)

- An archive is hashed while it downloads and unpacked only when the hash
  matches the lockfile (or, for a new entry, the index).
- It unpacks into a temporary folder beside its place and is renamed in, so
  two installs at once can't show each other half a package. Losing the race
  is fine: the contents are the same.
- The client checks the archive against the same path rules and size limits as
  the registry (`mahina-registry.md`, "The archive"). Another registry may not
  have checked.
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
- **Q2:** compile each package to something the VM loads, or the whole program
  with its packages? Settled by measuring calls across the boundary once AOT
  supports `require`.

## 14. Decisions

Bart, 2026-12-28: packages are pure mahina; compiling after install is
optional; short names, with an installed package winning over a file unless
the extension is written; a shared cache; `std` is reserved for system
packages; mahina is its own package type in gothab.

Not asked, decided by claude and open to review: minimal version selection
(§6); one version per package; no fall-through once a package's name matched
(§5.2); custom searchers not applying inside packages (§5.2); the lockfile's
name (§4); `.mah` files only, no data files (§9); requiring formatted source
to publish (§9); `add csv` meaning `std/csv` (§8).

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

- `src/stdlib/package.zig`, `src/lsp/config.zig`, doc 74 §7.4, doc 83 §3.
- `aot/whole/README.md` on `experiment/aot`.
- Go's minimal version selection: https://research.swtch.com/vgo-mvs
