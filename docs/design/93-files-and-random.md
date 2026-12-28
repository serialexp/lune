# 93 — Filesystem Operations, CPU Count, and Seeded Random Generators

Status: Approved (ready for implementation once packages land on main)
Owner: polar-finch
Last updated: 2026-12-28

## Implementation status

*Tracks the phases in [§10 Phasing](#10-phasing).*

### Done

- [x] **Design review.** Settled Q1–Q8 and review findings (octal string modes, `userdata` type name, mid-traversal error paths, built-in vs caller `max_depth`, interrupt/terminate polling, identity-based `remove_all` CWD/ancestor guard and safe handle-stack reopen, `agent-ui` `fs.glob`/`fs.list` alignment, frozen/holey table rules).
- [x] **Phase 1 — Pinned PRNG core and `HeapRng` object.** Self-contained `src/rng.zig` (Xoshiro256++, SplitMix64, SHA-256 string seeding), `ObjectType.rng` GC object, keyframe serialization (`SnapshotFile` v32 → v33, provisional), `math.rng` methods (`next_u64`, `float`, `int`, `bool`, `choice`, `shuffle`, `sample`), and `tools/fuzz/rng.mah` migration.
- [x] **Phase 2 — Host seam, effect-log v15 (provisional), and OS backend.** `HostSystem.VTable` additions (`stat`, `probe`, `listDir`, `walkDir`, `mkdir`, `mkdtemp`, `chmod`, `removeAll`, `cpuCount`), `EffectKind` additions (`EffectFile` v14 → v15), POSIX fd-relative and Windows reparse-safe `host_system.zig` implementations with interrupt/terminate polling and CWD-ancestor identity guard, and `os.cpu_count()`.
- [x] **Phase 3 — `fs` stdlib module, glob matcher, and `pkg_resolve` wiring.** `src/stdlib/fs.zig` (`exists`, `is_dir`, `stat`, `list`, `walk`, `glob`, `mkdir`, `mkdtemp`, `chmod`, `remove_all`), pure `O(|pat| · |text|)` two-pointer glob matcher (wasm-clean, zero recursion/allocations), `pkg_resolve.builtin_modules` update (`"fs"`), `docs/lua-stdlib-inventory.csv` update, C/Rust/wasm embedding coverage, and `tools/lib/fs.mah` simplification.

- [x] **Phase 4 — Scale, replay, and adversarial verification.** Run every example in this doc, 100k-entry verification, symlink-cycle & TOCTOU tests (including bounded FD-stack reopen symlink swap), record/replay parity with files deleted before replay, and full gates (`just test`, `just hashgate`, `zig build wasm`, Rust tests, ReleaseSafe).

### Outstanding

*(All phases complete.)*

---

## 1. Problem and scope

Rewriting mahina's Python tooling (`tools/hashgate.mah`, `tools/fuzz_jit.mah`, `bench/run.mah`, `tools/lib/fs.mah`) in mahina exposed two clusters of missing standard-library primitives (`TODO.md`, *"What the Python tools needed that mahina lacks"*):

1. **Filesystem & machine queries:** `tools/lib/fs.mah` shells out via `proc.run` to `find`, `test -d`, `mkdir -p`, `mktemp -d`, `chmod`, `rm -rf`, and `nproc`/`getconf`, and probes file existence with `pcall(io.open, p, "rb")`.
2. **Independent seeded PRNGs:** `math.random` is a single VM-wide generator with integer seeds only and no collection helpers, so `tools/fuzz/rng.mah` re-implements a 64-bit SplitMix64 PRNG and Fisher-Yates helpers in pure mahina.

This doc settles the design for:

- Directory listing, recursive walk, and globbing (`list`, `walk`, `glob`)
- Metadata queries (`stat`, `exists`, `is_dir`)
- Directory creation (`mkdir` with parents), temporary directories (`mkdtemp`), permission changes (`chmod`), and recursive deletion (`remove_all`)
- Logical CPU count (`os.cpu_count`)
- Independent, deterministic, keyframe-preserving seeded PRNG instances (`math.rng`) with `choice`, `shuffle`, and `sample`, plus the fate of `tools/fuzz/rng.mah`

**Out of scope:** JIT trace recording/lowering (all new functions run as ordinary native calls; JIT work is on hold), file-watching, symlink creation (`symlink`/`readlink`), file copying, and streaming byte buffers.

**Branch baseline:** Built on top of the packages work (`doc 92`), which bumps `EffectFile` to **v14** (adding `EffectKind.file_exists = 23`) and `SnapshotFile` to **v32** (`Keyframe.pkg_resolved`), and introduces `src/pkg_resolve.zig`'s canonical `builtin_modules` list. Exact next format numbers (`v15` / `v33`) are provisional and renumbered at landing time if another feature lands first.

---

## 2. API surface, signatures, and examples

Filesystem operations live in a new built-in `fs` module, CPU count lives at `os.cpu_count()`, and seeded PRNG instances live at `math.rng([seed])` (decisions recorded in [§11 Decisions](#11-decisions)).

### 2.1 Error convention

Consistent with `io` (doc 65 §4.4), `os`, and `aio`:

- **Invalid arguments** (wrong type, bad option key/value, bad mode string/range, empty integer interval, invalid glob syntax, `NUL` byte in a path, non-UTF-8 path, empty path `""` in `remove_all`) **always raise** a catchable located error before touching the host or the effect log.
- **`fs.remove_all` unsafe-target refusal** (`.`, `..`, trailing `.`/`..`, CWD, any ancestor of CWD, filesystem root, or mount root) depends on host path/CWD state, so it **always raises** a catchable located error (in both default and `--lua-io-errors` modes) **and logs** status `3` (`unsafe_path`) in `.fs_remove_all` so record/replay reproduces the refusal deterministically independent of the replay host's CWD.
- **Host failures** (not found, permission denied, already exists, not a directory, directory not empty, non-UTF-8 directory entry, symlink loop, limit exceeded, I/O error) **raise a catchable located error by default** formatted from mahina's own `ErrorClass.text()` (never OS `strerror`), e.g. `cannot list 'src/missing': not found`.
- **Mid-traversal failures (`walk`, `glob`, `remove_all`):**
  - If a child entry vanishes (`not_found`) between being listed and being opened/statted/unlinked, it is **skipped silently**.
  - Any other error (`permission_denied`, `not_utf8`, `symlink_loop`, `limit_exceeded`, `other`) names **the offending path** (not the root), e.g. `cannot walk 'a/secret': permission denied` or `cannot walk 'a/bad_dir': not valid UTF-8`.
  - `walk` and `glob` fail immediately on the first non-`not_found` error.
  - `remove_all` continues deleting every other entry it can, then fails with the **first** non-`not_found` error, naming that offending path.
  - The failing path is recorded inside the effect's byte payload (§5.1–§5.2) so replay produces the byte-identical error message.
- Under `--lua-io-errors` (`Vm.io_errors == .lua`), host failures on `fs.*` return `nil, msg, code` (where `code` is `@intFromEnum(ErrorClass)`), matching `io`/`os`/`aio`, and pin `io_error_mode` on first call.
- **`fs.exists(path)` and `fs.is_dir(path)` are boolean predicates**: they return `false` whenever the path cannot be statted (`not_found`, `not_a_directory`, broken symlink, `permission_denied`), raising only on invalid arguments — matching `agent-ui`'s `fs.exists`/`fs.is_dir`, Python's `os.path.exists`/`isdir`, and Rust's `Path::exists`/`is_dir`.
- **`ErrorClass` additions** (append-only, `src/system.zig`):
  - `not_a_directory = 11` (`"not a directory"`) — e.g. `fs.list("file.txt")`, `fs.mkdir("file.txt/sub")`.
  - `symlink_loop = 12` (`"too many levels of symbolic links"`).
  - `limit_exceeded = 13` (`"limit exceeded"`) — built-in depth or entry limit reached.

### 2.1.1 Mode values (no octal numeric literals in mahina)

mahina has no `0o755` numeric literal (`0o755` is a syntax error). Permission modes therefore use **octal strings** as their canonical form (with integers `0..4095` also accepted as input):

- **Accepted inputs** (`fs.chmod`, `fs.mkdir`'s `mode` option):
  - An octal string of 1–4 ASCII digits `'0'..'7'` (optional leading `'0'`, e.g. `"755"`, `"0755"`, `"644"`, `"1777"`, `"0"`). Empty strings, `"0o755"`, non-octal characters, or strings longer than 4 digits raise a bad-argument error.
  - An integer in `0..4095` (`0x000..0xFFF`, e.g. `tonumber("755", 8)` = `493`). Negative values or values above `4095` raise a bad-argument error.
- **Returned value** (`fs.stat(path).mode`):
  - Canonical octal string: 3 zero-padded octal digits (`"644"`, `"755"`, `"000"`) when special bits are clear (`mode <= 0x1FF`), or 4 zero-padded octal digits (`"1777"`, `"4755"`) when setuid/setgid/sticky bits are set.
  - Because `fs.stat(a).mode` is an accepted input to `fs.chmod` and `fs.mkdir`, `fs.chmod(b, fs.stat(a).mode)` round-trips directly.

### 2.2 Filesystem functions (`fs`)

All relative paths resolve against the host's owned working directory (`os.getcwd()` / `os.chdir()`), exactly like `io.open` and `os.remove`.

#### `fs.exists(path) -> boolean`

Returns `true` if `path` exists (following symlinks; a broken symlink returns `false`), `false` otherwise. Works for files, directories, pipes, sockets, and devices — **distinct** from `require`'s internal `file_exists` effect (v14), which returns `false` for directories.

```lua
if fs.exists("mahina.toml") then
    print("project found")
end
```

#### `fs.is_dir(path) -> boolean`

Returns `true` if `path` exists and is a directory (following symlinks), `false` otherwise.

```lua
if fs.is_dir("tests") then
    print("tests directory exists")
end
```

#### `fs.stat(path [, opts]) -> table`

Returns metadata for `path` (follows symlinks by default; pass `{ follow_symlinks = false }` for `lstat` semantics). Raises on missing path or host error.

Returned table fields:

| Field | Type | Meaning |
| --- | --- | --- |
| `kind` | `string` | `"file"`, `"directory"`, `"symlink"`, `"fifo"`, `"socket"`, `"char_device"`, `"block_device"`, or `"other"` |
| `size` | `integer` | Size in bytes (`0` for non-regular entries if OS reports 0) |
| `mode` | `string` | Canonical octal permission string (`"755"`, `"644"`, `"1777"` on POSIX; `"444"` if read-only else `"666"` / `"777"` for dir on Windows); accepted directly by `fs.chmod` and `fs.mkdir` |
| `mtime_ns` | `integer` | Modification time, nanoseconds since Unix epoch (UTC), matching `system.Fingerprint.mtime_ns` |
| `readonly` | `boolean` | `true` if the owner-write bit is clear (POSIX) or `FILE_ATTRIBUTE_READONLY` is set (Windows) |

Note: `atime` is intentionally omitted (filesystems mount `noatime`/`relatime` and `std.Io.File.Stat.atime` is nullable). `inode`/`dev` are intentionally omitted from the Lua table (platform-specific and leak host filesystem internals; cycle detection uses them only inside the host walk).

```lua
local info = fs.stat("zig-out/bin/mahina")
print(info.kind, info.size, info.mode)
fs.chmod("copy_of_mahina", info.mode)

local link = fs.stat("current", { follow_symlinks = false })
if link.kind == "symlink" then
    print("symlink detected")
end
```

#### `fs.list(dir [, opts]) -> { string... }`

Lists the immediate entry names of `dir` (excluding `.` and `..`), sorted in lexicographical UTF-8 byte order. Returns bare entry names as strings (`{ "a.mah", "sub" }`) — no trailing `"/"` on directories and no `details` option (use `fs.walk(dir, { max_depth = 1 })` when kinds are needed). Raises `not_found` if `dir` does not exist, `not_a_directory` if `dir` is not a directory, and `not_utf8` (naming `dir`) if any entry name is not valid UTF-8 unless `skip_non_utf8 = true`.

Options:

- `max_entries` (integer, default `1000000`, `0` = unlimited beyond `effect_log_limit`).
- `skip_non_utf8` (boolean, default `false`): when `true`, skips entries whose OS name is not valid UTF-8 instead of failing with `not_utf8`.

```lua
for _, name in ipairs(fs.list("tools/fuzz")) do
    print(name)
end
```

#### `fs.walk(dir [, opts]) -> { { path = string, name = string, kind = string, depth = integer }... }`

Recursively traverses `dir` and returns a flat array of entries in deterministic depth-first pre-order, with sibling entries within each directory sorted in lexicographical UTF-8 byte order. Paths are relative to `dir` using `/` separators on every platform (e.g. `"shapes/general.mah"`). Does not include `dir` itself.

Options:

| Option | Type | Default | Meaning |
| --- | --- | --- | --- |
| `follow_symlinks` | `boolean` | `false` | Follow directory symlinks (with cycle detection, §6.1) |
| `skip_hidden` | `boolean` | `false` | Skip files and prune directories whose name starts with `.` |
| `skip_non_utf8` | `boolean` | `false` | Skip entries (and do not enter subdirectories) whose OS name is not valid UTF-8; when `false`, fails with `not_utf8` naming the containing directory |
| `kinds` | `{ string... }` | `nil` (all) | Filter returned entries to these kinds (e.g. `{"file"}`); directories are still traversed |
| `max_depth` | `integer` | `nil` (built-in ceiling `256`) | When **supplied by the caller** (`1..4096`), stops descending quietly at that depth (`1` = immediate children with kinds). When **omitted**, encountering a directory deeper than the built-in limit (`256`) raises `limit_exceeded` naming that directory |
| `max_entries` | `integer` | `1000000` | Maximum kept entries before failing with `limit_exceeded` (`0` = unlimited) |

```lua
for _, e in ipairs(fs.walk("bench", { skip_hidden = true, kinds = { "file" } })) do
    print(e.path, e.depth)
end
```

#### `fs.glob(pattern [, root [, opts]]) -> { string... }`

Finds paths matching a glob pattern, sorted in lexicographical UTF-8 byte order.

- When `root` is omitted or `nil`, `pattern` is matched relative to the working directory and returned paths match `pattern`'s prefix (leading `./` stripped, matching `agent-ui`: `fs.glob("tools/fuzz/*.mah")` returns `{ "tools/fuzz/configs.mah", ... }`).
- When `root` is provided, `pattern` is matched relative to `root` and returned paths are relative to `root` with `/` separators (e.g. `fs.glob("**/*.mah", "tools")` returns `{ "fuzz/configs.mah", ... }`).
- Supported glob syntax (pure Zig, wasm-clean, linear-time DP / backtracking-free so pathological `*a*a*a*b` patterns cannot blow up; matches `globset` `literal_separator(true)`):
  - `*` — any sequence of characters except `/`
  - `?` — any single UTF-8 code point except `/`
  - `**` — zero or more path segments (only valid as a full segment: `**/...`, `.../**`, `.../**/...`)
  - `[abc]`, `[a-z]`, `[!a-z]` — character class (cannot match `/`)
  - `{a,b,c}` — single-level brace alternation (e.g. `**/*.{mah,lua}`; nested braces rejected with a bad-arg error)
- **Hidden files and entry kinds (aligned with `agent-ui`, §4):**
  - By default (`skip_hidden = false`), wildcards (`*`, `?`, `**`) **match hidden files and dot-directories**, matching `agent-ui`'s `WalkBuilder::hidden(false)` + `globset`. Pass `{ skip_hidden = true }` to skip dotfiles and prune dot-directories (e.g. `.git`, `.zig-cache`).
  - By default, `fs.glob` returns **files only** (matching `agent-ui`'s `t.is_file()` filter); pass `kinds` (e.g. `{ kinds = { "file", "directory" } }`) to include directories or symlinks.
  - Unlike `agent-ui` (which is a git-repo coding tool), mahina's `fs.glob` does **not** read `.gitignore`/global gitignore or hardcode skipping `.git`/`.jj` (§4 explains why).
- Options: `skip_hidden` (default `false`), `skip_non_utf8` (default `false`), `follow_symlinks` (default `false`), `kinds` (default `{ "file" }`), `max_depth` (caller cutoff `1..4096`; omitted = built-in limit `256` raising `limit_exceeded`), `max_entries` (default `1000000`, `0` = unlimited).
- **Implementation efficiency:** `fs.glob` computes the literal directory prefix of `pattern` (e.g. `"tools/fuzz/"` for `"tools/fuzz/*.mah"`), walks only that subtree at the host layer with traversal depth bounded when the pattern contains no `**`, and matches in the host before encoding the result — so only matching paths consume output scratch, effect-log bytes, and VM heap.

```lua
local scripts = fs.glob("bench/**/*.{mah,lua}", nil, { skip_hidden = true })
for _, p in ipairs(scripts) do
    print(p)
end
```

#### `fs.mkdir(path [, opts]) -> true`

Creates directory `path`. Options:

- `parents` (boolean, default `true`): when `true`, creates missing parent directories and succeeds if `path` already exists as a directory (still fails with `exists` / `not_a_directory` if `path` or an ancestor is a non-directory). When `false`, creates only the final component and raises `not_found` if parent is missing or `exists` if `path` already exists.
- `mode` (octal string or integer `0..4095`, default `"777"`, subject to process umask on POSIX; ignored on Windows).

```lua
fs.mkdir("build/out/artifacts")
fs.mkdir("private_dir", { parents = false, mode = "700" })
```

#### `fs.mkdtemp([prefix [, dir]]) -> string`

Creates a new, uniquely named empty directory with mode `0700` on POSIX (owner-only, preventing symlink/temp-dir races) and returns its path.

- `prefix`: optional filename prefix (default `"mahina_"`). Must be a single path component (no `/`, `\`, `..`, or `NUL`).
- `dir`: optional parent directory (default: host temp directory, same `RealSystem.tempDir()` as `os.tmpname()`).
- Uses 8 random base-62 characters from `mio.hostEntropy` with exclusive `mkdir` (retries up to 100 times on `EEXIST`), matching `RealSystem.tmpname`.

```lua
local tmp = fs.mkdtemp("hashgate_")
-- ... write files under tmp ...
fs.remove_all(tmp)
```

#### `fs.chmod(path, mode) -> true`

Changes permissions on `path` (follows symlinks on POSIX, matching `chmod(2)`).

- `mode`: octal string (`"755"`, `"0644"`, `"1777"`) or integer in `0..4095` (§2.1.1). Invalid values raise a bad-argument error.
- POSIX: `fchmodat(AT_FDCWD, path, mode, 0)`.
- Windows: sets `FILE_ATTRIBUTE_READONLY` when `(mode & 0x80) == 0` (owner-write bit `0200` octal) and clears it when set; execute, group, and other bits are ignored (matching Python `os.chmod` and Zig `File.Permissions`).

```lua
fs.chmod("dist/mahina", "755")
fs.chmod("dist/copy", fs.stat("dist/mahina").mode)
```

#### `fs.remove_all(path) -> boolean`

Recursively removes `path` and everything beneath it. Returns `true` if `path` existed and was removed, or `false` if `path` did not exist.

- Never follows symlinks (§6.2). If `path` itself is a symlink (or Windows reparse point / junction), removes the symlink itself without touching its target.
- Refuses empty path `""`, the current working directory, any ancestor of the current working directory, and any filesystem root — however spelled (`"."`, `".."`, `"sub/.."`, absolute paths, symlinks/bind mounts) — by comparing OS directory identities (§6.2).
- On a mid-tree error other than `not_found`, continues removing everything else it can and then fails with the first error, naming the offending path (§2.1).

```lua
local removed = fs.remove_all(tmp)
```

### 2.3 Machine query (`os`)

#### `os.cpu_count() -> integer`

Returns the number of logical CPUs available to the process (always `>= 1`). Uses `std.Thread.getCpuCount()` on real OS hosts (verified in Zig 0.17.0 `lib/std/Thread.zig:293`, guaranteed `>= 1`), falling back to `1` only if the OS query fails.

```lua
local jobs = math.max(1, os.cpu_count() // 2)
```

### 2.4 Independent seeded random generators (`math.rng`)

Constructor: `math.rng([seed]) -> rng`.

- `seed` omitted or `nil`: acquires one `u64` seed through the VM's existing `obtainRandomSeed` boundary (`.random_seed` effect, deterministic fixed seed when the `random` group is off, host entropy when on).
- `seed` is an integer: seeds deterministically (pure, logs no effect).
- `seed` is a string: hashes the UTF-8 bytes with SHA-256 into the 256-bit state (pure, logs no effect).
- Any other type raises a bad-argument error before touching the entropy boundary.

Following `File` (`src/value.zig:241`, `src/io.zig:334`): `type(r)` returns `"userdata"`, and `tostring(r)` returns `"rng (0x<hex_display_number>)"` (or `"rng (<object N>)"` when formatted without display numbers). Its metatable lives on a hidden module table `"@rng"` (same pattern as `"@file"` in `src/stdlib/io.zig:45`).

| Method | Signature | Behaviour |
| --- | --- | --- |
| `:next_u64()` | `r:next_u64() -> integer` | Raw 64-bit signed integer (`@bitCast` of `u64` output) |
| `:float()` | `r:float() -> number` | Uniform IEEE-754 double in `[0, 1)` with 53 random bits |
| `:int(m [, n])` | `r:int(n)` / `r:int(lo, hi) -> integer` | Unbiased integer in `[1, n]` (1 arg; `n >= 1`) or `[lo, hi]` (2 args; `lo <= hi`). Note: unlike `math.random(0)`, `r:int(0)` raises `"interval is empty"` — use `r:next_u64()` for raw 64-bit draws |
| `:bool([p])` | `r:bool([p]) -> boolean` | `true` with probability `p` (default `0.5`; `p <= 0` → `false`, `p >= 1` → `true`; `NaN` raises bad-arg) |
| `:choice(seq)` | `r:choice(seq) -> value` | Uniformly picks raw `seq[i]` for `1 <= i <= n` where `n = Table.length(seq)` (raw `#`, ignoring `__len`). Raises bad-arg if `seq` is not a table or `n == 0`. On a table with holes below the Lua border `n`, a picked hole returns `nil` |
| `:shuffle(seq)` | `r:shuffle(seq) -> seq` | In-place Fisher-Yates shuffle of raw `seq[1..n]` (`n = Table.length(seq)`), returning `seq`. If `seq` is frozen (`t.isReadonly()`), raises `readonlyError()` immediately before drawing from the RNG (even when `n <= 1`, matching `table.insert`/`table.remove`). Holes below `n` move as `nil` values |
| `:sample(seq, k)` | `r:sample(seq, k) -> { value... }` | Returns a new array of `k` elements chosen without replacement from raw `seq[1..n]` (`n = Table.length(seq)`, `0 <= k <= n`; raises bad-arg if `k < 0` or `k > n`); does not mutate `seq`. Holes below `n` may appear as `nil` in the result |

```lua
local r = math.rng("general:42")
local x = r:float()                   -- [0, 1)
local n = r:int(1, 100)               -- [1, 100]
local coin = r:bool(0.25)             -- true 25% of the time
local pick = r:choice({ "a", "b", "c" })
local deck = r:shuffle({ 1, 2, 3, 4, 5 })
local hand = r:sample(deck, 3)
```

---

## 3. System groups, embedding, and wasm

| Surface | System group | Group off (`MH_SYSTEM_*` = 0) | C / Rust embedding | wasm (`wasm_entry.zig`) |
| --- | --- | --- | --- | --- |
| `fs.exists`, `fs.is_dir`, `fs.stat`, `fs.list`, `fs.walk`, `fs.glob`, `fs.mkdir`, `fs.mkdtemp`, `fs.chmod`, `fs.remove_all` | `files` (`MH_SYSTEM_FILES`) | Not installed (`fs == nil`, `package.loaded.fs == nil`) | Off by default (`Config::default()` has `System::NONE`); opt-in via `MH_SYSTEM_FILES` / `System::FILES` | `playground_groups` has `.files = false`, so `fs == nil`. (If a future wasm host enables `files` with an in-memory `HostSystem`, `list`/`stat`/`walk`/`glob` work against its vtable; unimplemented vtable hooks return `.other`.) |
| `os.cpu_count` | `env` (`MH_SYSTEM_ENV`) | Not installed (`os.cpu_count == nil`) | Off by default; opt-in via `MH_SYSTEM_ENV` / `System::ENV` | `playground_groups` has `.env = false`, so `os.cpu_count == nil`. |
| `math.rng` (and methods) | **Core** (always installed); omitted seed uses `random` group | Always installed! `math.rng(seed)` is 100% pure; `math.rng()` without seed uses the fixed deterministic default seed when `random` group is off | Always available with zero host permissions; deterministic by default | Always available; `math.rng()` draws from `wasmRandomSeed` (since `playground_groups.random == true`) and logs `.random_seed`. |

**Replay VMs:** A replay VM enables the recording's `system_groups` with `vm.system = null`. Because every host call goes through the record/replay seam before touching `vm.system`, replay never touches the host filesystem or CPU count — even on wasm replaying a CLI recording.

**`Groups` bit budget:** `system.Groups` (`src/system.zig:47`) is `packed struct(u8)` with 7 of 8 bits used (`files`, `stdio`, `env`, `time`, `clock`, `random`, `proc`) and 1 spare bit (`_pad: u1`). Reusing `files` and `env` preserves the existing `MH_SYSTEM_*` bitmask with zero C/Rust ABI churn.

---

## 4. Comparison with `agent-ui`'s `fs` module and built-in module naming

`agent-ui` embeds mahina with `groups.files = false` and installs its own staged-edit `fs` global (`~/Projects/agent-ui/crates/mahina-script/src/files.rs` and `~/Projects/agent-ui/docs/fs-script.md`). Comparing every overlapping name:

| Name | `agent-ui` `fs` (verified in `files.rs:1388-1525`) | mahina `fs` | Alignment & explicit differences |
| --- | --- | --- | --- |
| `fs.exists(path)` | `boolean` | `boolean` | **Identical** |
| `fs.is_dir(path)` | `boolean` | `boolean` | **Identical** |
| `fs.list(dir)` | Sorted array of strings; **appends `"/"` to directory names** and **skips `.git`** | Sorted array of bare entry name strings; no trailing `"/"`, does not hide `.git` | **Intentional difference:** a general stdlib `fs.list` must not mutate directory names or make `.git` invisible; use `fs.walk(dir, { max_depth = 1 })` when kinds are needed |
| `fs.glob(pat [, root])` | `globset` `literal_separator(true)`, leading `./` stripped, **includes hidden files** (`WalkBuilder::hidden(false)`), **returns files only**, **applies `.gitignore`/global gitignore and skips `.git`/`.jj`** | `literal_separator(true)`, leading `./` stripped, **includes hidden files by default** (`skip_hidden = false`), **returns files only by default** (`kinds = { "file" }`), **no `.gitignore`/`.git`/`.jj` filtering** | **Hidden-file & files-only defaults match `agent-ui`.** **Intentional difference:** mahina does not read `.gitignore` or `~/.config/git/ignore` (host-global config would break determinism and prevent globbing build outputs/caches) and does not hardcode skipping `.git`/`.jj` (pass `{ skip_hidden = true }` to prune dot-directories) |
| `fs.mkdir(path)` | Creates directory (with parents) | `fs.mkdir(path [, opts])` (`parents = true` default) | **1-arg form identical** |
| `fs.remove(path)` | Removes a file or empty dir (staged) | Not added here (`os.remove` already exists for single file/empty dir); recursive delete is named `fs.remove_all(path)` | Deliberately distinct name for destructive recursive delete |
| `fs.stat`, `fs.walk`, `fs.mkdtemp`, `fs.chmod`, `fs.remove_all` | Not in `agent-ui` | Added in mahina `fs` | No name collision |
| `fs.view`, `fs.lines`, `fs.read`, `fs.write`, `fs.append`, `fs.replace*`, `fs.begin/commit/abort/staged/unstage`, `fs.copy`, `fs.rename` | `agent-ui` staged editor ops | Not in mahina `fs` (`io.open`, `os.rename`, `aio.read/write` already exist) | No name collision |

### 4.1 What happens when an embedding host installs its own `fs`

1. **Standard embedding (`groups.files = false`, e.g. `agent-ui`):** `Vm.enableSystem` does not create global `fs` and `stdpackage.syncLoaded` does not populate `package.loaded["fs"]`. The host's global `fs` table works with zero interference.
   - Under doc 92 §5.2 rule 2, if `"fs"` is in `pkg_resolve.builtin_modules`, a guest script calling `require("fs")` checks `package.loaded["fs"]` then `package.preload["fs"]` (and does **not** fall through to `package.path`). Therefore, an embedder that installs its own `fs` global and wants `require("fs")` to return it should also set `package.loaded["fs"]` (or `package.preload["fs"]`) — exactly as doc 92 §5.2 intends for host-provided modules.
2. **Embedding with `groups.files = true` AND a custom host `fs`:**
   - If the host installs its `fs` global *after* `enableSystem`, it replaces global `fs` (and should update `package.loaded["fs"]` if `require("fs")` should match).
   - If the host installs its `fs` global *before* `enableSystem`, `Vm.defineNative` looks up the existing global table via `getOrCreateModuleTable("fs")` and overwrites/merges mahina's `fs.*` functions into it. Embedding docs should state: either keep `System::FILES` off when supplying a custom `fs`, or install host overrides after `enableSystem`.

### 4.2 Cost of adding a built-in module name under doc 92

In `lune-packages`, `src/pkg_resolve.zig` defines the single canonical `builtin_modules` list (`_G`, `package`, `coroutine`, `string`, `table`, `math`, `os`, `io`, `json`, `debug`, `proc`, `aio`) shared by runtime `require`, manifest/lockfile validation, and the LSP.

Adding `"fs"` to `builtin_modules` has two permanent consequences under doc 92:

1. **Manifests:** No `mahina.toml` dependency key may be named `"fs"` (refused by `mahina add`/`install`).
2. **Local files:** `require("fs")` always resolves via rule 2 (built-in / `package.preload`), never a project file `fs.mah` or `fs/init.mah`. Code wanting a local file with that name must write `require("fs.mah")` (rule 1, explicit extension) or place it under a namespace (like `tools/lib/fs.mah` → `require("tools.lib.fs")`, which is unaffected).

Placing seeded PRNGs on `math.rng` adds zero additional reserved module names.

---

## 5. Determinism, effect log, and replay

Every host query and host mutation goes through the `off`/`record`/`replay` boundary (doc 65 §2, §4.2):

- **`off`:** Calls `vm.system`; logs nothing.
- **`record`:** Calls `vm.system`, encodes the result canonically, logs **one** effect per Lua call (checking `effect_log_limit` before appending), and builds the Lua result from the same canonical representation so `record` and `replay` construct identical heap objects in identical allocation order.
- **`replay`:** Never touches `vm.system`. Reads the next effect from the log and returns the exact same result (or raises the exact same error) with all files deleted or on a different OS/architecture.

### 5.1 Effect kinds and wire version (`EffectFile` v14 → v15, provisional)

Built on top of packages v14 (`file_exists = 23`):

| `EffectKind` | Tag | Operations | Payload (`Effect.Result`) |
| --- | --- | --- | --- |
| `fs_mutate` *(existing)* | `12` | `os.remove`, `os.rename`, **`fs.mkdir`**, **`fs.chmod`** | `value(nil)`, or `fail(ErrorClass)` |
| `fs_tmpname` *(existing)* | `13` | `os.tmpname`, **`fs.mkdtemp`** | `string(path)` or `fail(ErrorClass)` |
| `fs_stat` *(new)* | `24` | `fs.stat` | `bytes` (26-byte fixed record: `u8 kind`, `u8 flags` [bit 0 = readonly], `u64 size`, `u64 mode`, `i64 mtime_ns`), or `fail(ErrorClass)` |
| `fs_list` *(new)* | `25` | `fs.list`, `fs.walk`, `fs.glob` | `bytes` (single compact sorted record OR failed record carrying offending path, §5.2) |
| `cpu_count` *(new)* | `26` | `os.cpu_count` | `value(int)` (positive logical CPU count) |
| `fs_probe` *(new)* | `27` | `fs.exists`, `fs.is_dir` | `value(boolean)` |
| `fs_remove_all` *(new)* | `28` | `fs.remove_all` | `bytes` (`[u8 status]`: `0` = removed `true`, `1` = missing `false`, `2` = failed `[u8 ErrorClass] [u32 path_len] [UTF-8 offending_path]`, `3` = `unsafe_path` refusal) |

Notes:

- **`fs_probe` (27) vs `file_exists` (23):** `fs.exists` and `fs.is_dir` log `fs_probe` with a `boolean` result rather than reusing `file_exists` (23), because `file_exists` specifically means "readable non-directory file" for `require` ambiguity checks (`st.kind != .directory`), whereas `fs.exists` returns `true` for directories too. Keeping `fs_probe` separate also avoids logging 26-byte `fs_stat` records for simple boolean probes.
- **Why `fs_remove_all` uses `bytes` (28) instead of `fs_mutate` (12):** When `remove_all` fails mid-tree (e.g. `permission_denied` on `tmp/a/locked`), the error message must name `tmp/a/locked`, not `tmp`. Carrying the offending path inside the `EffectBytes` record (the same pattern `proc_run` uses in `src/stdlib/proc.zig:552-555`) ensures replay produces the exact same error message without changing `Effect.Result`.
- **`io_error_mode` pin:** Every `fs.*` call that can fail calls `interp.noteIoErrorMode(vm)` before the effect, just like `io`/`os`/`aio`.

### 5.2 Single byte-record encoding for `fs_list` (no per-entry effects)

Following `EffectKind.environ` (doc 75 §4, `src/stdlib/os.zig:485`) and `EffectKind.proc_run` (`src/stdlib/proc.zig:552`), `fs.list`, `fs.walk`, and `fs.glob` each log **one** `fs_list` `EffectBytes` record for the entire call — never one effect per entry.

Binary layout (little-endian):

```
[u8 status]       -- 0 = ok, 1 = failed
if status == 1:
  [u8  error_class]
  [u32 path_len] [path_len bytes UTF-8 offending path]
if status == 0:
  [u8  format]    -- 0 = names/paths only (list/glob), 1 = walk (path + kind + depth)
  [u32 count]     -- number of entries
  repeat count times:
    if format == 0:
      [u32 len] [len bytes UTF-8 path/name]
    if format == 1:
      [u8 kind] [u16 depth] [u32 len] [len bytes UTF-8 rel_path]
```

- **Why single record, not chunked:** The entire result is already materialized as a Lua table returned by one call, and `EffectLog` already stores variable-length `ByteSpan` blobs (`file_read`, `environ`, `proc_run`). Chunking would complicate replay cursor framing without reducing total bytes in the log.
- **Canonical ordering:** Before encoding, entries are sorted in **unsigned lexicographical UTF-8 byte order** (which equals Unicode code-point order, independent of locale and OS `readdir` order). For `walk`, each directory's immediate entries are sorted before recursing, producing deterministic depth-first pre-order.
- **Identical construction:** In `record` mode, the VM builds the returned Lua table (or formats the failure message from the recorded offending path) from the encoded byte buffer using the exact same decoder as `replay`, guaranteeing identical string interning order, table allocation order, error messages, and object IDs. In `off` mode, the VM skips copying into `EffectLog.bytes` and decodes directly from the temporary scratch buffer.
- **Replay validation:** The decoder checks `status`, `count`, buffer bounds, valid `ErrorClass`/`kind` enum tags, and `std.unicode.utf8ValidateSlice` on every string/path, returning `error.EffectKindMismatch` on any malformed log (matching `buildEnvironTable`).
- **Effect-log budget:** `Vm.effect_log_limit` (default `1 MiB`, `--effect-log-limit <bytes>`, `0` for unlimited; debug sessions already set `0`) is enforced by `chargeEffectLog` before appending. A recording that lists a huge tree past the cap fails cleanly with the non-catchable `EffectLogLimit` error telling the user to raise `--effect-log-limit` — entries are never silently truncated.

### 5.3 Non-UTF-8 filenames

mahina strings are valid UTF-8 (doc 65 D3). On POSIX, raw filenames can contain arbitrary non-UTF-8 bytes; on Windows, UTF-16 paths can contain unpaired surrogates (WTF-8).

- **Input path arguments** (`stat`, `list`, `walk`, `glob`, `mkdir`, `chmod`, `remove_all`, `mkdtemp`): already valid UTF-8 because they are mahina strings (checked for embedded `NUL` bytes, which raise a bad-argument error).
- **Discovered filenames** (`list`, `walk`, `glob`): never omitted silently by default. When a directory contains a non-UTF-8 entry name, the call fails with `ErrorClass.not_utf8` naming **the directory** (which is valid UTF-8, carried in the `fs_list` failure record). Passing `{ skip_non_utf8 = true }` opts into skipping non-UTF-8 entries (and not descending into non-UTF-8-named subdirectories).
- **`remove_all`:** Operates on raw OS directory entry names inside `host_system.zig` without UTF-8 conversion, so `fs.remove_all` **always** cleans up directories even if they contain non-UTF-8 filenames. If a mid-tree error occurs on a path containing non-UTF-8 bytes, the offending path is encoded lossily (UTF-8 replacement character `U+FFFD`) before logging so the failure record is always valid UTF-8.

---

## 6. Symlinks, TOCTOU safety, Windows, and limits

### 6.1 Symlink cycles in `walk` and `glob`

- **Default (`follow_symlinks = false`):** Directory symlinks are never entered. In `walk`, a symlink is reported with `kind = "symlink"` and not descended into. Cycles are impossible.
- **When `follow_symlinks = true`:** Maintain an active-ancestor stack of unique file identities `(dev: u64, ino: u64)` on POSIX (from `fstat` on each opened directory fd) and `(volume_serial: u32, file_index: u64)` on Windows (from `GetFileInformationByHandle` / `FILE_ID_INFO`).
  - Before descending into a directory (whether real dir or followed symlink), `fstat` the opened directory handle and check whether its identity is already on the current ancestor stack.
  - If present: do not descend (skip the cycle edge; the entry itself is still reported with `kind = "symlink"` or `"directory"`), avoiding infinite recursion while still allowing non-cyclic DAGs (two symlinks to the same subtree in different branches are both visited).
  - Built-in depth ceiling (`256` when `opts.max_depth` is omitted, or `4096` hard ceiling) bounds recursion depth and open directory handle count, raising `ErrorClass.limit_exceeded` naming the directory if crossed.

### 6.2 Symlink, CWD-ancestor, and TOCTOU safety in `remove_all`

`fs.remove_all` must **never** follow a symlink out of the target tree — even if another process concurrently replaces a subdirectory with a symlink while `remove_all` is running (TOCTOU attack) — and must **never** delete the working directory, any ancestor of it, or a filesystem root.

- **Target path parsing & pinned-parent resolution (before any OS work):**
  - Reject empty path `""` up front before touching the host or effect log.
  - Parse `path` into `(parent, bare_name, had_trailing_sep)` using platform path syntax without lexically collapsing intermediate `..` (so `..` after a symlink is resolved faithfully by the OS). Immediately reject roots (`/`, `//`, `C:\`, `C:`, `\\server\share`, `\\?\C:\`, `\\?\UNC\...`) and ambiguous terminal `.` / `..` components (`dir/.`, `dir/sub/..`, `link/.`, `link/..`, Windows non-verbatim `. `/ `.. `) with `.unsafe_path` before touching the filesystem.
  - Pin `parent_dir` with `openDir(parent, .{ .follow_symlinks = true })` and perform EVERY root stat, open, unlink, and final `rmdir` on bare `bare_name` relative to `parent_dir` (never re-resolving `path` from CWD).
- **Empty/CWD/ancestor/root/mount guard (fail-closed, identity-based):**
  - When the target is a directory (opened no-follow relative to `parent_dir`, and verified non-reparse-point on Windows), compute OS directory identities `(dev, ino)` (POSIX) or `(volume_serial, file_index)` (Windows).
  - Refuse (`.unsafe_path`, failing **closed** on any open/identity error or exhausting the 4,096-step ancestor walk before proving root) if `target` matches CWD, any ancestor of CWD, any filesystem root (`parent_id == target_id`), any cross-device mount root (`parent_id.dev != target_id.dev`), or any same-device bind mount (`target/.. != pinned_parent`).
- **Root path handling (relative to `pinned_parent`):** Inspect `bare_name` with no-follow (`statFile(..., .{ .follow_symlinks = false })`):
  - If `not_found`: return `false`.
  - If non-directory or symlink AND `had_trailing_sep` (e.g. `link/`, `link//`, `file/`, `dangling/`): refuse with `ErrorClass.not_a_directory` and delete **nothing**.
  - If bare symlink (or Windows reparse point): unlink the link itself (`deleteFile`, or `deleteDir` on Windows for directory reparse points) relative to `pinned_parent` without descending; return `true`.
  - If bare non-directory: unlink via handle-relative `deleteFile` (with handle-relative Windows readonly clear on `AccessDenied`); return `true`.
  - If directory: open strictly no-follow relative to `pinned_parent`, verify non-reparse-point on Windows (failing with `not_a_directory` if `had_trailing_sep`), run the fail-closed CWD/ancestor/root/mount guard above, descend, and finish with `pinned_parent.deleteDir(bare_name)`.
- **Recursive descent (fd-relative, zero path re-resolution):**
  - Every child is operated on relative to its open parent directory handle (`dir_fd`), never by concatenating paths from CWD.
  - **POSIX:** Verified in Zig 0.17.0 `std.Io.Dir.openDir` (`lib/std/Io/Threaded.zig:5388`): passes `O_RDONLY | O_DIRECTORY | O_NOFOLLOW` to `openat`. If a subdirectory is swapped for a symlink between `readdir` and `openat`, the kernel atomically rejects `openat` with `ELOOP`/`ENOTDIR` (`error.SymLinkLoop` / `error.NotDir`), and we fall back to `unlinkat(parent_fd, name, 0)` to unlink the symlink itself without ever crossing it. Files and symlinks are removed via `unlinkat(parent_fd, name, 0)`; emptied subdirectories via `unlinkat(parent_fd, name, AT_REMOVEDIR)`.
  - **Windows:** Verified in Zig 0.17.0 `std.Io.Dir.openDirWindows` (`lib/std/Io/Threaded.zig:5521`): passes `DIRECTORY_FILE | OPEN_REPARSE_POINT` to `NtCreateFile`. **Crucial Windows subtlety:** on Windows, `OPEN_REPARSE_POINT` *succeeds* when opening a directory symlink or NTFS junction (unlike POSIX `O_NOFOLLOW`, which fails with `ELOOP`). Therefore, after opening any child directory handle on Windows, we **must** inspect its attributes (`GetFileInformationByHandleEx` / `FileAttributeTagInfo` on the handle itself) and if `FILE_ATTRIBUTE_REPARSE_POINT` is set, immediately close the handle and remove the reparse point via `deleteDir` (`RemoveDirectoryW`) without calling `iterate` on it.
  - **Bounded open FDs with safe sub-quadratic reopening:** Keep `root_dir` permanently open at slot 0 and maintain a bounded stack of open directory handles (default cap `64`, parameterized in tests so small-cap reopen paths are directly tested) alongside the relative component names from `root_dir`. Whenever descent exceeds the handle-stack cap and an ancestor must be reopened to pop back up, reopen **component-by-component from the deepest open ancestor** using `openDir(cur, component, .{ .follow_symlinks = false })` (plus the Windows `FILE_ATTRIBUTE_REPARSE_POINT` check and interrupt/terminate polling on every step), retaining both a trailing window below the target and evenly-spaced checkpoint handles within `max_fds` so deep-chain unwind stays `O(depth log depth)` instead of `O(depth^2)`. Never reconstruct a path from CWD. If any component was swapped for a symlink during the reopen (`ELOOP`/`ENOTDIR` on POSIX or `FILE_ATTRIBUTE_REPARSE_POINT` on Windows), abort that subtree immediately without crossing the link (and record the error if appropriate). `std.Io.Dir.deleteTree` is a cost model for bounded FDs, not our safety proof; Phase 4 includes a dedicated symlink-swap test at the handle-reopen boundary.
  - **Continue-on-error:** On a mid-tree failure other than `not_found` (which is skipped as already gone), record the first `(ErrorClass, offending_path)` and keep removing sibling entries and subtrees before returning that first failure.

### 6.3 Windows behaviour summary

- **Path separators:** Accept both `/` and `\` on input; emit `/` in `walk` and `glob` relative paths so scripts and globs behave identically on Linux, macOS, and Windows.
- **Symlinks & junctions:** Treated as `kind = "symlink"` in `stat(..., { follow_symlinks = false })`, `list`, and `walk`; never followed by `remove_all`.
- **`chmod`:** Maps `(mode & 0x80) == 0` (owner-write bit `0200` octal) to `FILE_ATTRIBUTE_READONLY`; other POSIX permission bits are ignored.
- **`mkdtemp`:** Uses `TEMP`/`TMP`/`USERPROFILE` via `RealSystem.tempDir()` and exclusive directory creation.
- **Read-only files in `remove_all`:** On Windows, deleting a file with `FILE_ATTRIBUTE_READONLY` fails with `AccessDenied` even when the owner has full control (breaking cleanup of `.git/objects` packs). On `AccessDenied` during Windows `remove_all`, open the entry handle-relative to `parent_dir` with `NtCreateFile(..., OPEN_REPARSE_POINT | NON_DIRECTORY_FILE)`, verify it is not a reparse point, clear `FILE_ATTRIBUTE_READONLY` via `NtSetInformationFile(.Basic)`, and retry `parent_dir.deleteFile` once without ever resolving from CWD. POSIX permission checks remain unchanged.

### 6.4 Explicit limits and cancellation

| Limit | Default | Configurable? | On breach |
| --- | --- | --- | --- |
| `walk` / `glob` depth | Built-in limit `256` when `opts.max_depth` is omitted | `opts.max_depth` (`1..4096`) | Caller-supplied `max_depth` stops descending **quietly** at that depth; hitting the built-in limit (`256` when omitted, or hard ceiling `4096`) raises `ErrorClass.limit_exceeded` naming that directory |
| `list` / `walk` / `glob` kept entries | `1,000,000` | `opts.max_entries` (`0` = unlimited) | Raises `ErrorClass.limit_exceeded` |
| `effect_log_limit` (record mode) | `1 MiB` | `--effect-log-limit <bytes>` (`0` = unlimited) | Non-catchable `Error.EffectLogLimit` |
| Glob pattern length | `4,096` bytes | No | Raises bad-argument error |
| Glob brace alternatives | `64` per `{...}` group, no nesting | No | Raises bad-argument error |
| `mkdtemp` retries | `100` | No | Fails with `ErrorClass.exists` |

**Bounding time and memory on huge filtered trees (`glob` / `kinds`):** A pattern that returns 10 files out of a tree with millions of entries does not trip `max_entries`. Two mechanisms bound it cleanly:

1. **Memory bound:** `skip_hidden`, `kinds`, and glob matching run inside the host loop *before* appending to the output byte arena, so scratch memory is bounded by **kept** entries (plus `O(depth)` open handles and the current directory's immediate entries for sorting), not total visited entries.
2. **Interrupt & debugger termination polling:** The VM passes a lightweight poll callback `pollStop(ctx) -> ?StopReason` into `walkDir` / `listDir` / `removeAll`, checked **between directories** (and every `4,096` entries inside a single huge flat directory):
   - Checks `vm.heap.interruptPending()` (`src/gc.zig:1298`, set by Ctrl-C / `Heap.requestInterrupt`) → closes all open handles, logs no effect, and unwinds with non-catchable `Error.Interrupted`.
   - Checks `vm.debug` (`DebugHooks.flags.load(.acquire)`, `src/interp.zig:946`): if `DebugHooks.flag_terminate` is set (`terminate` / `disconnect`), closes all handles, logs no effect, and unwinds with non-catchable `Error.DebugTerminated`. (Debugger `pause` stops at the next bytecode instruction prologue once the native returns, because `DebugHooks.check` captures keyframes only at prologues where `frame.pc` is published.)

---

## 7. Seeded random generators

### 7.1 Algorithm (pinned in `src/rng.zig`, zero stdlib drift)

Currently `Vm.rng` (`src/interp.zig:17483`) delegates to Zig's `std.Random.Xoshiro256` and `std.Random.float(f64)`. Because Zig stdlib is pre-1.0 (Rule Z-1), **we own the exact bit-level algorithm in a small, pure, wasm-clean `src/rng.zig`** and use it for **both** `HeapRng` and `Vm.rng` (`math.random`):

1. **Core engine — Xoshiro256++** (Blackman & Vigna; same recurrence Zig 0.17.0 uses in `std.Random.Xoshiro256`):
   - State: `s: [4]u64`, invariant: not all four words zero.
   - `nextU64()`:
     ```zig
     const r = std.math.rotl(u64, self.s[0] +% self.s[3], 23) +% self.s[0];
     const t = self.s[1] << 17;
     self.s[2] ^= self.s[0];
     self.s[3] ^= self.s[1];
     self.s[1] ^= self.s[2];
     self.s[0] ^= self.s[3];
     self.s[2] ^= t;
     self.s[3] = std.math.rotl(u64, self.s[3], 45);
     return r;
     ```
2. **Integer seeding (`seedInt(x: u64)`):** 4 steps of SplitMix64 (`z += 0x9e3779b97f4a7c15`, `z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9`, `z = (z ^ (z >> 27)) * 0x94d049bb133111eb`, `z ^ (z >> 31)`), identical to `std.Random.Xoshiro256.init(x)`. If all 4 words were ever 0, set `s[0] = 1`.
3. **String seeding (`seedBytes(bytes: []const u8)`):** SHA-256 (`std.crypto.hash.sha2.Sha256`, FIPS 180-4 fixed bit-level spec) of `bytes` → 32 bytes decoded as 4 little-endian `u64` words `s[0..4]`. If all 4 words are 0 (astronomically impossible, `2^-256`), set `s[0] = 1`. Uses all 256 state bits with no birthday bottleneck and zero platform/endian variance.
4. **Float in `[0, 1)` (`nextFloat()`):**
   ```zig
   const mantissa: u64 = self.nextU64() >> 11; // exact 53-bit integer in [0, 2^53)
   return @as(f64, @floatFromInt(mantissa)) * (1.0 / 9007199254740992.0); // * 2^-53
   ```
   - Exact IEEE-754 dyadic rational (power-of-two scaling has zero rounding error on every IEEE-754 platform).
   - Exactly **1** `nextU64()` draw per float (predictable consumption, no branch/loop, matches Lua 5.4 and `tools/fuzz/rng.mah`).
   - Note: `math.random()` switches from Zig's `std.Random.float(f64)` to this pinned formula too (Rule #8: no backwards-compat burden), so `math.random` and `math.rng` share one engine and never drift on a Zig upgrade.
5. **Unbiased integer in `[lo, hi]` (`nextIntRange(lo: i64, hi: i64)`):**
   - `span: u64 = @as(u64, @bitCast(hi)) -% @as(u64, @bitCast(lo))`.
   - Bitmask rejection sampling (`projectU64`, identical to `src/interp.zig:17415`): compute smallest `(1 << k) - 1 >= span`, draw `r = nextU64() & mask` until `r <= span`, return `@bitCast(@as(u64, @bitCast(lo)) +% r)`.
   - Handles the full `[math.mininteger, math.maxinteger]` range without signed overflow.
6. **Collection helpers (raw `#`, frozen-table safe):**
   - All three use raw `Table.length()` (`src/table.zig:754`, the same Lua border `#t` used by `table.insert`, `table.remove`, and `table.sort`) and raw `Table.get`/`Table.set` without invoking `__len`/`__index`/`__newindex` metamethods, keeping them pure, non-reentrant, and free of yield hazards. On a table with holes, `Table.length()` returns a Lua border `n`: holes below `n` read as `nil` in `choice`/`sample` and swap as `nil` in `shuffle`.
   - `choice(seq)`: raises bad-arg if `n == 0`; `idx = nextIntRange(1, n)`; return raw `seq[idx]`.
   - `shuffle(seq)`: checks `if (t.isReadonly()) return vm.readonlyError();` **before** drawing from the RNG (even when `n <= 1`, matching `table.insert`/`table.remove`), then runs Fisher-Yates from `i = n` down to `2`: `j = nextIntRange(1, i)`, swap raw `seq[i]` and `seq[j]`.
   - `sample(seq, k)`: validates `0 <= k <= n`, then runs partial Fisher-Yates over `1..n`. When `k * 4 >= n`, copies `n` `Value`s into a scratch buffer and runs `k` swaps; when `k * 4 < n`, tracks swapped indices in a sparse hash map so `r:sample(big_100k_array, 5)` runs in `O(k)` time and memory instead of `O(#seq)` (Rule #20).

**Cross-platform & cross-tier bit-identity:** Every operation above uses only fixed-width integer arithmetic (`u64`, wrapping `+%`, `^`, `<<`, `>>`, `rotl`) and one exact power-of-two `f64` multiply. No `usize` dependence, no host endianness dependence, no libc `rand()`, no floating-point rounding ambiguity — guaranteed bit-identical across Linux x86-64/arm64, macOS, Windows, wasm32, and all execution tiers (tier-0, trace, native JIT).

### 7.2 GC object and keyframe state (`SnapshotFile` v32 → v33)

- New `ObjectType.rng` in `src/object.zig`, backed by `src/rng.zig`'s `RngObject`:
  ```zig
  pub const RngObject = struct {
      header: GcHeader,
      state: Rng, // [4]u64 = 32 bytes
  };
  ```
  Total size: 48 bytes (`GcHeader` 16 B + 32 B state), zero GC child pointers (marking sets black immediately; sweep frees directly; no destructor needed).
- **Keyframe serialization (`schema/trace.json`, `src/keyframeser.zig`):**
  - Bump `snapshot_format_version` from `32` (packages branch) to `33`.
  - Add `HeapRng` (`when: value === 11`, next free `HeapObject` tag after `HeapHostNative = 10`):
    ```json
    "HeapRng": {
      "sequence": [
        { "name": "s0", "type": "uint64" },
        { "name": "s1", "type": "uint64" },
        { "name": "s2", "type": "uint64" },
        { "name": "s3", "type": "uint64" }
      ]
    }
    ```
  - On restore: validate `(s0 | s1 | s2 | s3) != 0` (else `error.InvalidVmState` / `error.InvalidRngState`), identical to `VmState.rng` (`src/keyframeser.zig:1960`).
  - Hidden method table `"@rng"` is registered in `base_natives`, and both the shared `@rng` metatable and its `__index` methods table are frozen (`readonly = true`, matching `@file`) so script code cannot corrupt method dispatch or snapshot restoration.

### 7.3 What becomes of `tools/fuzz/rng.mah`

Today `tools/fuzz/rng.mah` is required by `tools/fuzz/configs.mah` and `tools/fuzz/generate.mah` (which passes the `rng` instance into `tools/fuzz/shapes/*.mah`). Those callers use: `choice`, `random` (`float`), `randint` (`int`), `shuffle`, `sample`, plus three small conveniences: `randrange(a [, b])`, `choice_char(str)`, and `choices_weighted(items, weights)`.

Plan:

- Replace the pure-mahina SplitMix64 + FNV-1a engine in `tools/fuzz/rng.mah` with `math.rng(seed)`.
- Either delete `tools/fuzz/rng.mah` completely (replacing `randrange(a, b)` with `r:int(a, b - 1)`, `randrange(n)` with `r:int(0, n - 1)`, and moving the 10-line `choice_char`/`choices_weighted` helpers into `tools/fuzz/generate.mah` and `tools/fuzz/configs.mah`), or keep a ~25-line thin wrapper in `tools/fuzz/rng.mah` backed by `math.rng`. Deleting `tools/fuzz/rng.mah` removes the duplicate PRNG abstraction cleanly; note that switching from SplitMix64 to Xoshiro256++ changes which program each numeric fuzz seed generates (expected — fuzzer seeds are reproducible for a given binary revision, not frozen forever; existing bug repros are saved as `.lua` files).

---

## 8. Scale and performance analysis (100,000 entries)

Rule #20 requires analyzing realistic and adversarial scale before implementation. Budget target: a tree of **100,000 entries** (e.g. a large monorepo or build tree; average relative path length ~48 bytes, ~5,000 directories).

### 8.1 Host traversal & sorting (zero per-entry heap allocations)

- **Allocation strategy (hot-loop discipline):** During `list`/`walk`/`glob`, the host writes all entry names/paths into **one** flat `std.ArrayList(u8)` byte arena and records lightweight `EntryRef { off: u32, len: u32, kind: u8, depth: u16 }` structs (12 bytes each) in **one** `std.ArrayList(EntryRef)`.
  - At 100,000 entries × 48 B avg path: byte arena = **~4.8 MB**, `EntryRef` array = **1.2 MB**, total host scratch = **~6.0 MB** (amortized ~12 doublings total, **0 per-entry allocations**).
- **Syscalls:**
  - `list`/`walk`/`glob` use `d_type` from `getdents64` (Linux) / `readdir` (macOS) and `FileAttributes` from `NtQueryDirectoryFile` (Windows): **0 `stat` syscalls per entry** on modern filesystems (ext4, btrfs, tmpfs, APFS, NTFS). Only filesystems returning `DT_UNKNOWN` fall back to `fstatat(dir_fd, name, AT_SYMLINK_NOFOLLOW)`.
  - Open directory FDs bounded by depth (`<= max_depth`, default 256, typically 5–15).
  - Warm-cache Linux NVMe traversal of 100k entries: **~40–120 ms**.
- **Sorting:** `std.mem.sortUnstable` on `EntryRef` (for `list`/`glob`, or per-directory slice for `walk`): `O(N log N)` (~1.7M comparisons for a single 100k-file directory; much less for a 5k-directory tree where each dir has ~20 entries): **~10–25 ms**.

### 8.2 Wire encoding and `effect_log_limit`

- **Single `fs_list` record size at 100,000 entries (48 B avg path):**
  - Format 0 (`list` names / `glob` paths): `6 + 100,000 × (4 + 48)` = **5.2 MB**.
  - Format 1 (`walk` `{ path, kind, depth }`): `6 + 100,000 × (1 + 2 + 4 + 48)` = **5.5 MB**.
- **In `off` mode (normal CLI execution):** `EffectLog` is unused (**0 bytes** logged). The VM builds the Lua table straight from the host's sorted arena and frees the 6 MB scratch immediately.
- **In `record` mode:** `5.2–5.5 MB` exceeds the default `1 MiB` `Vm.effect_log_limit` and triggers the non-catchable `EffectLogLimit` error as designed (doc 65 §4.5). Users recording large-tree tools pass `--effect-log-limit 0` (or e.g. `--effect-log-limit 16777216`); debug sessions already set `effect_log_limit = 0`.

### 8.3 VM heap footprint (strings vs per-entry tables)

| Return shape (100,000 entries, 48 B avg) | VM objects allocated | Est. live heap | Notes |
| --- | --- | --- | --- |
| Array of strings (`list`, `glob`) | 100,000 interned `String`s (~96 B each incl. header + intern slot) + 1 dense array `Table` (100k × 8 B `Value` = 0.8 MB) | **~11 MB** | Pre-sized array table (`newTableArray(count)`) → 0 rehashes |
| Array of `{ path, name, kind, depth }` tables (`walk`) | 100k path `String`s + up to 100k name `String`s (many deduplicated by interning) + 100k 4-key `Table`s (`~270 B` each per `src/gc.zig:68`) | **~45–50 MB** | Pre-sized with `newTableSized(4)`; kind strings (`"file"`, `"directory"`, …) interned once; `kinds` / `skip_hidden` / `glob` filter in the host *before* allocating Lua objects |

**Takeaway:** Filtering (`skip_hidden`, `kinds`, glob matching) happens inside the host traversal before encoding or allocating Lua values, so `fs.glob("bench/**/*.{mah,lua}", nil, { skip_hidden = true })` in a repo with 100k `.zig-cache` files allocates only the ~80 matching strings, not 100k throwaway tables. Default `max_entries` is set to `1,000,000` so large repositories are not artificially refused while still capping runaway queries.

### 8.4 PRNG performance

- `HeapRng` is 48 bytes, zero child pointers, zero heap allocation on any draw (`float`, `int`, `bool`, `choice`, `shuffle`).
- `sample(seq, k)` uses a sparse swap map when `k * 4 < #seq`, giving `O(k)` time and memory instead of `O(#seq)`.
- `tools/fuzz_jit.mah` currently spends ~50–100 ms generating 300 programs in pure-mahina SplitMix64; native Xoshiro256++ eliminates the Lua-level PRNG overhead while keeping determinism across all tiers.

---

## 9. Testing and verification plan

- **Unit tests (Zig, `std.testing.allocator` leak-checked):**
  - `src/rng.zig`: pinned test vectors for Xoshiro256++ (`seedInt(0)` matches Zig's known vector, `seedBytes("abc")` pinned golden sequence), `[0, 1)` range invariants, full-64-bit `int(mininteger, maxinteger)` no-overflow, `type(r) == "userdata"`, `tostring(r)` format, `shuffle` on frozen table (including `#seq <= 1`, verifying RNG state did not advance), `choice`/`shuffle`/`sample` on tables with holes, `sample` sparse vs dense equivalence, keyframe capture/restore round-trip (`v33`) and all-zero state rejection.
  - Glob matcher: `*`, `?`, `**` (leading, middle, trailing, zero segments), `[abc]`/`[!a-z]`, `{a,b}`, hidden files matched by default and skipped with `skip_hidden = true`, files-only default vs `kinds`, leading `./` strip, adversarial pathological pattern `a*a*a*a*...*b` (verify linear-time / bounded step count — countable proxy, Rule #22), invalid syntax rejection.
  - `fs` operations on temp directories: `exists`, `is_dir`, `stat` (follow vs no-follow, octal string `mode`, round-trip `fs.chmod(b, fs.stat(a).mode)`), `list` sorted order (bare names, no trailing `/`), `walk` (`skip_hidden`, `skip_non_utf8`, `kinds`, caller `max_depth` quiet cutoff vs built-in depth limit raising `limit_exceeded`, `follow_symlinks = false` vs `true` with an actual symlink cycle), `glob`, `mkdir` (`parents = true/false`, string & int `mode`), `mkdtemp` (mode `0700`, uniqueness), `chmod` (string & int modes, invalid mode rejection), `remove_all` (non-empty nested tree, idempotent `false` on missing, root symlink does not delete target, subdir symlink inside tree does not delete target, CWD/ancestor/root identity guard for `"."`/`".."`/`"sub/.."`/abs-path, continue-on-error reporting first offending path, bounded FD-stack reopen with small test cap + symlink-swap test at reopen boundary, non-UTF-8 filename inside deleted tree), mid-traversal vanished-dir skip, mid-traversal unreadable-dir error naming the sub-path, and interrupt/terminate polling mid-walk.
  - Record/replay tests: record a script using every `fs.*`, `os.cpu_count`, and `math.rng` operation (including mid-tree errors in `walk` and `remove_all` and `not_utf8` naming the directory), **delete the entire temp tree**, then replay the effect log and assert byte-identical output, return values, and error messages; test `EffectLogLimit` hit on large listing; test `--lua-io-errors` mode pinning (`IoErrorModeMismatch`).
  - Doc examples test: run every Lua example in this doc against the built CLI so none can drift from real mahina syntax or semantics.
  - System-group & embedding tests: C API (`MH_SYSTEM_NONE` vs `MH_SYSTEM_FILES` vs `MH_SYSTEM_ENV`), Rust crate (`embed/rust`), wasm build (`zig build wasm`), custom host `fs` global with `files = false` + `package.loaded.fs` with `require("fs")`.
  - Scale test (`#[ignore]`-style / separate or countable-proxy unit test per Rule #22): 100,000-entry tree confirming zero leaks, single `fs_list` effect, and bounded host allocations.
- **Inventory & tooling:**
  - Update `docs/lua-stdlib-inventory.csv` (Rule Z-5) with every added function.
  - Migrate `tools/lib/fs.mah` to use the new `fs.*` and `os.cpu_count()` (dropping `find`/`test -d`/`mkdir -p`/`mktemp -d`/`chmod`/`rm -rf`/`nproc` subprocesses) and migrate `tools/fuzz/` off `tools/fuzz/rng.mah`.

---

## 10. Phasing

1. **Phase 1 — Pinned PRNG core and `HeapRng` object.** `src/rng.zig`, `ObjectType.rng`, keyframe v33 (`schema/trace.json`, `src/keyframeser.zig`), `math.rng` + methods (`userdata` type, `rng (0x...)` tostring, frozen/holey table semantics), `math.random` unified onto `src/rng.zig`, `tools/fuzz/rng.mah` migration, unit + keyframe + replay tests.
2. **Phase 2 — Host seam, effect-log v15, and OS backend.** `system.zig` (`ErrorClass` additions, `HostSystem.VTable` hooks, stop-poll callback), `function.zig` / `effectlog.zig` / `effectser.zig` (v15), `host_system.zig` (POSIX fd-relative & Windows reparse-safe implementations, identity-based CWD/ancestor guard, safe handle-stack reopen, `cpuCount`), `os.cpu_count()`.
3. **Phase 3 — `fs` stdlib module, glob matcher, and `pkg_resolve` wiring.** Pure `O(|pat| · |text|)` two-pointer glob matcher (`src/glob.zig`), `src/stdlib/fs.zig`, `pkg_resolve.builtin_modules` update (`"fs"`), `docs/lua-stdlib-inventory.csv`, C/Rust/wasm embedding tests, `tools/lib/fs.mah` migration.
4. **Phase 4 — Scale, replay, and adversarial verification.** Run every example from this doc, 100k-entry verification, symlink-cycle & TOCTOU tests (including bounded FD-stack reopen symlink swap), delete-before-replay parity tests, full gates (`just test`, `just hashgate`, `zig build wasm`, Rust tests, ReleaseSafe).

---

## 11. Decisions

Settled during design review (2026-12-28):

- **Q1 — Module home:** New built-in `fs` module (`pkg_resolve.builtin_modules` adds `"fs"`).
- **Q2 — `fs.list(dir)` shape:** Bare entry name strings only, no `details` option (`fs.walk(dir, { max_depth = 1 })` gives kinds).
- **Q3 — `fs.mkdir` parents default:** `parents = true` by default (`{ parents = false }` opts into strict single-level creation).
- **Q4 — `fs.remove_all` on missing path:** Idempotent no-op returning `false`.
- **Q5 — Error convention:** Honours `--lua-io-errors` (raises by default; returns `nil, msg, code` under `--lua-io-errors`).
- **Q6 — Non-UTF-8 filenames:** Never omitted silently by default; fails with `not_utf8` naming the directory, with `{ skip_non_utf8 = true }` option on `list`/`walk`/`glob` to skip them.
- **Q7 — PRNG home:** `math.rng([seed])` on existing `math` (zero new reserved module names).
- **Q8 — `os.cpu_count()` system group:** `env` group (`MH_SYSTEM_ENV`).
