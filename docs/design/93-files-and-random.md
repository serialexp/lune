# 93 — Filesystem Operations, CPU Count, and Seeded Random Generators

Status: Draft (awaiting review)
Owner: polar-finch
Last updated: 2026-12-28

## Implementation status

*Tracks the phases in [§10 Phasing](#10-phasing).*

### Done

- *(none yet — design review pending)*

### Outstanding

- [ ] **Phase 1 — Pinned PRNG core and `HeapRng` object.** Self-contained `src/rng.zig` (Xoshiro256++, SplitMix64, SHA-256 string seeding), `ObjectType.rng` GC object, keyframe serialization (`SnapshotFile` v32 → v33), `math.rng` (or `random.new`) methods (`float`, `int`, `bool`, `choice`, `shuffle`, `sample`), and `tools/fuzz/rng.mah` migration.
- [ ] **Phase 2 — Host seam, effect-log v15, and OS backend.** `HostSystem.VTable` additions (`stat`, `listDir`, `walkDir`, `mkdir`, `mkdtemp`, `chmod`, `removeAll`, `cpuCount`), `EffectKind` additions (`EffectFile` v14 → v15), POSIX fd-relative and Windows reparse-safe `host_system.zig` implementations, and `os.cpu_count()`.
- [ ] **Phase 3 — `fs` stdlib module, glob matcher, and `pkg_resolve` wiring.** `src/stdlib/fs.zig` (`exists`, `is_dir`, `stat`, `list`, `walk`, `glob`, `mkdir`, `mkdtemp`, `chmod`, `remove_all`), pure glob matcher (wasm-clean), `pkg_resolve.builtin_modules` update, `docs/lua-stdlib-inventory.csv` update, C/Rust/wasm embedding coverage, and `tools/lib/fs.mah` simplification.
- [ ] **Phase 4 — Scale, replay, and adversarial verification.** 100k-entry benchmark/load test, symlink-cycle & TOCTOU tests, record/replay parity with files deleted before replay, and full gates (`just test`, `just hashgate`, `zig build wasm`, ReleaseSafe).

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
- Independent, deterministic, keyframe-preserving seeded PRNG instances (`math.rng` / `random.new`) with `choice`, `shuffle`, and `sample`, plus the fate of `tools/fuzz/rng.mah`

**Out of scope:** JIT trace recording/lowering (all new functions run as ordinary native calls; JIT work is on hold), file-watching, symlink creation (`symlink`/`readlink`), file copying, and streaming byte buffers.

**Branch baseline:** Built on top of the packages branch (`/home/bart/Projects/lune-packages`, doc 92), which bumps `EffectFile` to **v14** (adding `EffectKind.file_exists = 23`) and `SnapshotFile` to **v32** (`Keyframe.pkg_resolved`), and introduces `src/pkg_resolve.zig`'s canonical `builtin_modules` list.

---

## 2. API surface, signatures, and examples

The working names below use a new `fs` module for filesystem operations, `os.cpu_count` on `os`, and `math.rng` on `math`. Genuine naming and shape alternatives are listed neutrally in [§11 Questions](#11-questions).

### 2.1 Error convention

Consistent with `io` (doc 65 §4.4), `os`, and `aio`:

- **Invalid arguments** (wrong type, bad option key/value, empty integer interval, invalid glob syntax, `NUL` byte in a path, non-UTF-8 path) **always raise** a catchable located error before touching the host or the effect log.
- **Host failures** (not found, permission denied, already exists, not a directory, directory not empty, I/O error, limit exceeded) **raise a catchable located error by default** formatted from mahina's own `ErrorClass.text()` (never OS `strerror`), e.g. `cannot list 'src/missing': not found`.
- Under `--lua-io-errors` (`Vm.io_errors == .lua`), host failures on `fs.*` return `nil, msg, code` (where `code` is `@intFromEnum(ErrorClass)`), matching `io`/`os`/`aio` (see Q5 in §11 for the always-raise alternative).
- **`fs.exists(path)` and `fs.is_dir(path)` are boolean predicates**: they return `false` whenever the path cannot be statted (`not_found`, `not_a_directory`, broken symlink, `permission_denied`), raising only on invalid arguments — matching `agent-ui`'s `fs.exists`/`fs.is_dir`, Python's `os.path.exists`/`isdir`, and Rust's `Path::exists`/`is_dir`.
- **`ErrorClass` additions** (append-only, `src/system.zig`):
  - `not_a_directory = 11` (`"not a directory"`) — e.g. `fs.list("file.txt")`, `fs.mkdir("file.txt/sub")`.
  - `symlink_loop = 12` (`"too many levels of symbolic links"`).
  - `limit_exceeded = 13` (`"limit exceeded"`) — depth or entry limit reached.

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
| `mode` | `integer` | Permission bits (`0o7777` mask on POSIX; `0o444` if read-only else `0o666` / `0o777` for dir on Windows) |
| `mtime_ns` | `integer` | Modification time, nanoseconds since Unix epoch (UTC), matching `system.Fingerprint.mtime_ns` |
| `readonly` | `boolean` | `true` if the owner-write bit is clear (POSIX) or `FILE_ATTRIBUTE_READONLY` is set (Windows) |

Note: `atime` is intentionally omitted (filesystems mount `noatime`/`relatime` and `std.Io.File.Stat.atime` is nullable). `inode`/`dev` are intentionally omitted from the Lua table (platform-specific and leak host filesystem internals; cycle detection uses them only inside the host walk).

```lua
local info = fs.stat("zig-out/bin/mahina")
print(info.kind, info.size, string.format("%o", info.mode))

local link = fs.stat("current", { follow_symlinks = false })
if link.kind == "symlink" then
    print("symlink detected")
end
```

#### `fs.list(dir [, opts]) -> { string... }`

Lists the immediate entries of `dir` (excluding `.` and `..`), sorted in lexicographical UTF-8 byte order. Raises `not_found` if `dir` does not exist and `not_a_directory` if `dir` is not a directory.

Default return is an array of entry names (`{ "a.mah", "sub" }`), matching `agent-ui`'s `fs.list` (see Q2 in §11 for returning `{ name, kind }` tables vs `{ details = true }`). Options:

- `max_entries` (integer, default `100000`, `0` = no entry cap beyond `effect_log_limit`).
- *(If Q2 selects Option C)* `details` (boolean, default `false`): when `true`, each element is `{ name = string, kind = string }`.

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
| `kinds` | `{ string... }` | `nil` (all) | Filter returned entries to these kinds (e.g. `{"file"}`); directories are still traversed |
| `max_depth` | `integer` | `256` | Maximum recursion depth (`1` = immediate children only); deeper directories are not entered |
| `max_entries` | `integer` | `100000` | Maximum returned entries before failing with `limit_exceeded` |

```lua
for _, e in ipairs(fs.walk("bench", { skip_hidden = true, kinds = { "file" } })) do
    print(e.path, e.depth)
end
```

#### `fs.glob(pattern [, root [, opts]]) -> { string... }`

Finds paths matching a glob pattern, sorted in lexicographical UTF-8 byte order.

- When `root` is omitted or `nil`, `pattern` is matched relative to the working directory and returned paths match `pattern`'s prefix (e.g. `fs.glob("tools/fuzz/*.mah")` returns `{ "tools/fuzz/configs.mah", ... }`, matching `agent-ui`'s `fs.glob`).
- When `root` is provided, `pattern` is matched relative to `root` and returned paths are relative to `root` with `/` separators (e.g. `fs.glob("**/*.mah", "tools")` returns `{ "fuzz/configs.mah", ... }`).
- Supported glob syntax (pure Zig, wasm-clean, linear-time DP / backtracking-free so pathological `*a*a*a*b` patterns cannot blow up):
  - `*` — any sequence of characters except `/`
  - `?` — any single UTF-8 code point except `/`
  - `**` — zero or more path segments (only valid as a full segment: `**/...`, `.../**`, `.../**/...`)
  - `[abc]`, `[a-z]`, `[!a-z]` — character class (cannot match `/`)
  - `{a,b,c}` — single-level brace alternation (e.g. `**/*.{mah,lua}`; nested braces rejected with a bad-arg error)
- Options: `skip_hidden` (boolean, default `false`: when `true`, skips dotfiles and prunes dot-directories like `.git`/`.zig-cache`; when `false`, `*`/`?`/`**` match dotfiles too so `fs.glob("*")` and `fs.walk` have one consistent hidden-file rule), `follow_symlinks` (boolean, default `false`), `max_depth` (default `256`), `max_entries` (default `100000`).
- **Implementation efficiency:** `fs.glob` computes the literal directory prefix of `pattern` (e.g. `"tools/fuzz/"` for `"tools/fuzz/*.mah"`), walks only that subtree at the host layer with `max_depth` bounded by patterns without `**`, and matches in the host before encoding the result — so only matching paths enter the effect log and VM heap.

```lua
local scripts = fs.glob("bench/**/*.{mah,lua}", nil, { skip_hidden = true })
for _, p in ipairs(scripts) do
    print(p)
end
```

#### `fs.mkdir(path [, opts]) -> true`

Creates directory `path`. Options:

- `parents` (boolean, default `true` — see Q3 in §11): when `true`, creates missing parent directories and succeeds if `path` already exists as a directory (still fails with `exists` / `not_a_directory` if `path` or an ancestor is a non-directory). When `false`, creates only the final component and raises `not_found` if parent is missing or `exists` if `path` already exists.
- `mode` (integer, default `0o777`, subject to process umask on POSIX; ignored on Windows).

```lua
fs.mkdir("build/out/artifacts")
fs.mkdir("single_dir", { parents = false })
```

#### `fs.mkdtemp([prefix [, dir]]) -> string`

Creates a new, uniquely named empty directory with mode `0o700` on POSIX (owner-only, preventing symlink/temp-dir races) and returns its path.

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

- `mode`: integer bitmask in `0..0o7777` (e.g. `0o755`, `0o644`). Values outside `0..0o7777` raise a bad-argument error.
- POSIX: `fchmodat(AT_FDCWD, path, mode, 0)`.
- Windows: sets `FILE_ATTRIBUTE_READONLY` when `(mode & 0o200) == 0` and clears it when `(mode & 0o200) != 0`; execute, group, and other bits are ignored (matching Python `os.chmod` and Zig `File.Permissions`).

```lua
fs.chmod("dist/mahina", 0o755)
```

#### `fs.remove_all(path) -> boolean`

Recursively removes `path` and everything beneath it. Returns `true` if something was removed (and `false` if `path` did not exist — see Q4 in §11 for raising `not_found` instead).

- Never follows symlinks (§6.2). If `path` itself is a symlink (or Windows reparse point / junction), removes the symlink itself without touching its target.
- Refuses empty path `""`, `"."`, `".."`, and filesystem roots (`"/"`, `"C:\\"`, `"\\\\server\\share"`) with a bad-argument error as a safety guard against accidental footguns.

```lua
fs.remove_all(tmp)
```

### 2.3 Machine query (`os`)

#### `os.cpu_count() -> integer`

Returns the number of logical CPUs available to the process (always `>= 1`). Uses `std.Thread.getCpuCount()` on real OS hosts (verified in Zig 0.17.0 `lib/std/Thread.zig:293`, guaranteed `>= 1`), falling back to `1` only if the OS query fails.

```lua
local jobs = math.max(1, os.cpu_count() // 2)
```

### 2.4 Independent seeded random generators (`math.rng`)

Constructor: `math.rng([seed]) -> rng` (see Q7 in §11 for `random.new([seed])` alternative).

- `seed` omitted or `nil`: acquires one `u64` seed through the VM's existing `obtainRandomSeed` boundary (`.random_seed` effect, deterministic fixed seed when the `random` group is off, host entropy when on).
- `seed` is an integer: seeds deterministically (pure, logs no effect).
- `seed` is a string: hashes the UTF-8 bytes with SHA-256 into the 256-bit state (pure, logs no effect).
- Any other type raises a bad-argument error before touching the entropy boundary.

`type(r)` returns `"rng"`; `tostring(r)` returns `"rng: 0x<display_id>"` (deterministic display number, like `table`/`file`). Metatable lives on a hidden module table `"@rng"` (same pattern as `"@file"` in `src/stdlib/io.zig:45`).

| Method | Signature | Behaviour |
| --- | --- | --- |
| `:next_u64()` | `r:next_u64() -> integer` | Raw 64-bit signed integer (`@bitCast` of `u64` output) |
| `:float()` | `r:float() -> number` | Uniform IEEE-754 double in `[0, 1)` with 53 random bits |
| `:int(m [, n])` | `r:int(n)` / `r:int(lo, hi) -> integer` | Unbiased integer in `[1, n]` (1 arg; `n >= 1`) or `[lo, hi]` (2 args; `lo <= hi`). Note: unlike `math.random(0)`, `r:int(0)` raises `"interval is empty"` — use `r:next_u64()` for raw 64-bit draws |
| `:bool([p])` | `r:bool([p]) -> boolean` | `true` with probability `p` (default `0.5`; `p <= 0` → `false`, `p >= 1` → `true`; `NaN` raises bad-arg) |
| `:choice(seq)` | `r:choice(seq) -> value` | Uniformly picks `seq[i]` for `1 <= i <= #seq`. Raises bad-arg if `seq` is not a table or `#seq == 0` |
| `:shuffle(seq)` | `r:shuffle(seq) -> seq` | In-place Fisher-Yates shuffle of `seq[1..#seq]`, returning `seq` |
| `:sample(seq, k)` | `r:sample(seq, k) -> { value... }` | Returns a new array of `k` elements chosen without replacement from `seq[1..#seq]` (`0 <= k <= #seq`; raises bad-arg if `k < 0` or `k > #seq`); does not mutate `seq` |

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
| `os.cpu_count` | `env` (`MH_SYSTEM_ENV`) *(see Q8)* | Not installed (`os.cpu_count == nil`) | Off by default; opt-in via `MH_SYSTEM_ENV` / `System::ENV` | `playground_groups` has `.env = false`, so `os.cpu_count == nil`. |
| `math.rng` (and methods) | **Core** (always installed); omitted seed uses `random` group | Always installed! `math.rng(seed)` is 100% pure; `math.rng()` without seed uses the fixed deterministic default seed when `random` group is off | Always available with zero host permissions; deterministic by default | Always available; `math.rng()` draws from `wasmRandomSeed` (since `playground_groups.random == true`) and logs `.random_seed`. |

**Replay VMs:** A replay VM enables the recording's `system_groups` with `vm.system = null`. Because every host call goes through the record/replay seam before touching `vm.system`, replay never touches the host filesystem or CPU count — even on wasm replaying a CLI recording.

**`Groups` bit budget:** `system.Groups` (`src/system.zig:47`) is `packed struct(u8)` with 7 of 8 bits used (`files`, `stdio`, `env`, `time`, `clock`, `random`, `proc`) and 1 spare bit (`_pad: u1`). Reusing `files` and `env` preserves the existing `MH_SYSTEM_*` bitmask with zero C/Rust ABI churn.

---

## 4. Comparison with `agent-ui`'s `fs` module and built-in module naming

`agent-ui` embeds mahina with `groups.files = false` and installs its own staged-edit `fs` global. Comparing every overlapping name:

| Name | `agent-ui` `fs` | Proposed mahina `fs` | Alignment |
| --- | --- | --- | --- |
| `fs.exists(path)` | `boolean` | `boolean` | **Identical** |
| `fs.is_dir(path)` | `boolean` | `boolean` | **Identical** |
| `fs.list(dir)` | Sorted array of entry name strings; raises if missing or not a dir | Sorted array of entry name strings; raises if missing or not a dir *(Q2)* | **Identical** (under Q2 Option A/C) |
| `fs.glob(pat [, root])` | `fs.glob("crates/**/*.rs")` → sorted array of path strings | `fs.glob(pattern [, root [, opts]])` → sorted array of path strings | **1-arg form identical**; optional `root`/`opts` are pure extensions |
| `fs.mkdir(path)` | Creates directory | `fs.mkdir(path [, opts])` (parents by default, Q3) | **1-arg form identical** |
| `fs.remove(path)` | Removes a file or dir (staged) | Not added here (`os.remove` already exists for single file/empty dir); recursive delete is named `fs.remove_all(path)` | Deliberately distinct name for destructive recursive delete |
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

Adding `"fs"` (and `"random"`, if Q7 chooses a new module) to `builtin_modules` has two permanent consequences under doc 92:

1. **Manifests:** No `mahina.toml` dependency key may be named `"fs"` (refused by `mahina add`/`install`).
2. **Local files:** `require("fs")` always resolves via rule 2 (built-in / `package.preload`), never a project file `fs.mah` or `fs/init.mah`. Code wanting a local file with that name must write `require("fs.mah")` (rule 1, explicit extension) or place it under a namespace (like `tools/lib/fs.mah` → `require("tools.lib.fs")`, which is unaffected).

This is why Q1 (`fs` vs `os`) and Q7 (`math.rng` vs `random`) are called out explicitly in §11.

---

## 5. Determinism, effect log, and replay

Every host query and host mutation goes through the `off`/`record`/`replay` boundary (doc 65 §2, §4.2):

- **`off`:** Calls `vm.system`; logs nothing.
- **`record`:** Calls `vm.system`, encodes the result canonically, logs **one** effect per Lua call (checking `effect_log_limit` before appending), and builds the Lua result from the same canonical representation so `record` and `replay` construct identical heap objects in identical allocation order.
- **`replay`:** Never touches `vm.system`. Reads the next effect from the log and returns the exact same result (or raises the exact same error) with all files deleted or on a different OS/architecture.

### 5.1 Effect kinds and wire version (`EffectFile` v14 → v15)

Built on top of `lune-packages` v14 (`file_exists = 23`):

| `EffectKind` | Tag | Operations | Payload (`Effect.Result`) |
| --- | --- | --- | --- |
| `fs_mutate` *(existing)* | `12` | `os.remove`, `os.rename`, **`fs.mkdir`**, **`fs.chmod`**, **`fs.remove_all`** | `value(nil)` or `value(boolean)` (for `remove_all`), or `fail(ErrorClass)` |
| `fs_tmpname` *(existing)* | `13` | `os.tmpname`, **`fs.mkdtemp`** | `string(path)` or `fail(ErrorClass)` |
| `fs_stat` *(new)* | `24` | `fs.stat` | `bytes` (26-byte fixed record: `u8 kind`, `u8 flags` [bit 0 = readonly], `u64 size`, `u64 mode`, `i64 mtime_ns`), or `fail(ErrorClass)` |
| `fs_list` *(new)* | `25` | `fs.list`, `fs.walk`, `fs.glob` | `bytes` (single compact sorted record, §5.2), or `fail(ErrorClass)` |
| `cpu_count` *(new)* | `26` | `os.cpu_count` | `value(int)` (positive logical CPU count) |
| `fs_probe` *(new)* | `27` | `fs.exists`, `fs.is_dir` | `value(boolean)` |

Notes:

- **`fs_probe` (27) vs `file_exists` (23):** `fs.exists` and `fs.is_dir` log `fs_probe` with a `boolean` result rather than reusing `file_exists` (23) from `lune-packages`, because `file_exists` specifically means "readable non-directory file" for `require` ambiguity checks (`st.kind != .directory`), whereas `fs.exists` returns `true` for directories too. Keeping `fs_probe` separate also avoids logging 26-byte `fs_stat` records for simple boolean probes.
- **`fs.remove_all` on `fs_mutate`:** `fs_mutate` currently encodes `value(nil)` on success or `fail(ErrorClass)`. Allowing `value(boolean)` for `remove_all` (or `nil` if Q4 raises on missing) stays compatible with `EffectResult.value`.
- **`io_error_mode` pin:** Every `fs.*` call that can fail calls `interp.noteIoErrorMode(vm)` before the effect, just like `io`/`os`/`aio` (unless Q5 picks always-raise).

### 5.2 Single byte-record encoding for `fs_list` (no per-entry effects)

Following `EffectKind.environ` (doc 75 §4, `src/stdlib/os.zig:485`), `fs.list`, `fs.walk`, and `fs.glob` each log **one** `fs_list` `EffectBytes` record for the entire call — never one effect per entry.

Binary layout (little-endian):

```
[u8  format]      -- 0 = names only (list/glob), 1 = name+kind (list details),
                  -- 2 = walk (path + kind + depth)
[u32 count]       -- number of entries
repeat count times:
  if format == 0:
    [u32 len] [len bytes UTF-8 path/name]
  if format == 1:
    [u8 kind] [u32 len] [len bytes UTF-8 name]
  if format == 2:
    [u8 kind] [u16 depth] [u32 len] [len bytes UTF-8 rel_path]
```

- **Why single record, not chunked:** The entire result is already materialized as a Lua table returned by one call, and `EffectLog` already stores variable-length `ByteSpan` blobs (`file_read`, `environ`, `proc_run`). Chunking would complicate replay cursor framing without reducing total bytes in the log.
- **Canonical ordering:** Before encoding, entries are sorted in **unsigned lexicographical UTF-8 byte order** (which equals Unicode code-point order, independent of locale and OS `readdir` order). For `walk`, each directory's immediate entries are sorted before recursing, producing deterministic depth-first pre-order.
- **Identical construction:** In `record` mode, the VM builds the returned Lua table from the encoded byte buffer (the exact same `buildListTable` / `buildWalkTable` decoder used by `replay`), guaranteeing identical string interning order, table allocation order, and object IDs. In `off` mode, the VM skips copying into `EffectLog.bytes` and decodes directly from the temporary scratch buffer.
- **Replay validation:** The decoder checks `count`, buffer bounds, valid `kind` enum tag, and `std.unicode.utf8ValidateSlice` on every entry, returning `error.EffectKindMismatch` on any malformed log (matching `buildEnvironTable`).
- **Effect-log budget:** `Vm.effect_log_limit` (default `1 MiB`, `--effect-log-limit <bytes>`, `0` for unlimited; debug sessions already set `0`) is enforced by `chargeEffectLog` before appending. A recording that lists a huge tree past the cap fails cleanly with the non-catchable `EffectLogLimit` error telling the user to raise `--effect-log-limit` — entries are never silently truncated.

### 5.3 Non-UTF-8 filenames

mahina strings are valid UTF-8 (doc 65 D3). On POSIX, raw filenames can contain arbitrary non-UTF-8 bytes; on Windows, UTF-16 paths can contain unpaired surrogates (WTF-8).

- **Input path arguments** (`stat`, `list`, `walk`, `glob`, `mkdir`, `chmod`, `remove_all`, `mkdtemp`): already valid UTF-8 because they are mahina strings (checked for embedded `NUL` bytes, which raise a bad-argument error).
- **Discovered filenames** (`list`, `walk`, `glob`): two clean policies — **skip** non-UTF-8 entries (matching `os.environ()` skipping non-UTF-8 variables) vs **fail** the call with `ErrorClass.not_utf8`. Treated as an open choice in Q6 (§11).
- **`remove_all`:** Operates on raw OS directory entry names inside `host_system.zig` without UTF-8 conversion, so `fs.remove_all` **always** cleans up directories even if they contain non-UTF-8 filenames.

---

## 6. Symlinks, TOCTOU safety, Windows, and limits

### 6.1 Symlink cycles in `walk` and `glob`

- **Default (`follow_symlinks = false`):** Directory symlinks are never entered. In `walk`, a symlink is reported with `kind = "symlink"` and not descended into. Cycles are impossible.
- **When `follow_symlinks = true`:** Maintain an active-ancestor stack of unique file identities `(dev: u64, ino: u64)` on POSIX (from `fstat` on each opened directory fd) and `(volume_serial: u32, file_index: u64)` on Windows (from `GetFileInformationByHandle` / `FILE_ID_INFO`).
  - Before descending into a directory (whether real dir or followed symlink), `fstat` the opened directory handle and check whether its identity is already on the current ancestor stack.
  - If present: do not descend (skip the cycle edge; the entry itself is still reported with `kind = "symlink"` or `"directory"`), avoiding infinite recursion while still allowing non-cyclic DAGs (two symlinks to the same subtree in different branches are both visited).
  - Hard backstop: `max_depth` (default `256`) bounds both recursion depth and open directory fd count.

### 6.2 Symlink and TOCTOU safety in `remove_all`

`fs.remove_all` must **never** follow a symlink out of the target tree — even if another process concurrently replaces a subdirectory with a symlink while `remove_all` is running (TOCTOU attack).

- **Root path:** First inspect the root with no-follow (`lstat` / `statFile(..., .{ .follow_symlinks = false })`):
  - If `not_found`: return `false` (or raise `not_found` per Q4).
  - If symlink (or Windows reparse point): unlink the link itself (`deleteFile`, or `deleteDir` on Windows if it has the directory attribute, e.g. an NTFS junction or directory symlink) without descending.
  - If non-directory: `deleteFile`.
  - If directory: open it with `follow_symlinks = false` (`O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC` on POSIX; `FILE_OPEN_REPARSE_POINT` on Windows) and verify on Windows that the opened handle does not have `FILE_ATTRIBUTE_REPARSE_POINT` (closing and calling `RemoveDirectoryW` if it raced into a junction/symlink!).
- **Recursive descent (fd-relative, zero path re-resolution):**
  - Every child is operated on relative to its open parent directory handle (`dir_fd`), never by concatenating paths from the root.
  - **POSIX:** Verified in Zig 0.17.0 `std.Io.Dir.openDir` (`lib/std/Io/Threaded.zig:5388`): passes `O_RDONLY | O_DIRECTORY | O_NOFOLLOW` to `openat`. If a subdirectory is swapped for a symlink between `readdir` and `openat`, the kernel atomically rejects `openat` with `ELOOP`/`ENOTDIR` (`error.SymLinkLoop` / `error.NotDir`), and we fall back to `unlinkat(parent_fd, name, 0)` to unlink the symlink itself without ever crossing it! Files and symlinks are removed via `unlinkat(parent_fd, name, 0)`; emptied subdirectories via `unlinkat(parent_fd, name, AT_REMOVEDIR)`.
  - **Windows:** Verified in Zig 0.17.0 `lib/std/Io/Threaded.zig:5521`: `dirOpenDirWindows` passes `DIRECTORY_FILE | OPEN_REPARSE_POINT` to `NtCreateFile`. **Crucial Windows subtlety:** on Windows, `OPEN_REPARSE_POINT` *succeeds* when opening a directory symlink or NTFS junction (unlike POSIX `O_NOFOLLOW`, which fails with `ELOOP`). Therefore, after opening any child directory handle on Windows, we **must** inspect its attributes (`GetFileInformationByHandleEx` / `FileAttributeTagInfo` on the handle itself) and if `FILE_ATTRIBUTE_REPARSE_POINT` is set, immediately close the handle and remove the reparse point via `deleteDir` (`RemoveDirectoryW`) without calling `iterate` on it!
  - **Bounded open FDs:** Mirror Zig 0.17.0's `std.Io.Dir.deleteTree` strategy (keep a bounded stack of open parent fds up to e.g. 64; beyond that depth, close parent handles and restart from the deepest open handle as `deleteTreeMinStackSize` does), so deep trees never exhaust `RLIMIT_NOFILE`.

### 6.3 Windows behaviour summary

- **Path separators:** Accept both `/` and `\` on input; emit `/` in `walk` and `glob` relative paths so scripts and globs behave identically on Linux, macOS, and Windows.
- **Symlinks & junctions:** Treated as `kind = "symlink"` in `stat(..., { follow_symlinks = false })`, `list`, and `walk`; never followed by `remove_all`.
- **`chmod`:** Maps `(mode & 0o200) == 0` to `FILE_ATTRIBUTE_READONLY`; other POSIX permission bits are ignored.
- **`mkdtemp`:** Uses `TEMP`/`TMP`/`USERPROFILE` via `RealSystem.tempDir()` and exclusive directory creation.
- **Read-only files in `remove_all`:** On Windows, deleting a file with `FILE_ATTRIBUTE_READONLY` fails with `AccessDenied` even when the owner has full control (breaking cleanup of `.git/objects` packs). On `AccessDenied` during Windows `remove_all`, clear `FILE_ATTRIBUTE_READONLY` and retry `DeleteFileW` once (matching Go's `os.RemoveAll`). POSIX permission checks remain unchanged.

### 6.4 Explicit limits

| Limit | Default | Configurable? | On breach |
| --- | --- | --- | --- |
| `walk` / `glob` max depth | `256` | `opts.max_depth` (cap `4096`) | Stops descending past `max_depth` (not an error); cycle / hard cap raises `limit_exceeded` |
| `list` / `walk` / `glob` max entries | `100,000` | `opts.max_entries` (`0` = unlimited) | Raises `ErrorClass.limit_exceeded` |
| `effect_log_limit` (record mode) | `1 MiB` | `--effect-log-limit <bytes>` (`0` = unlimited) | Non-catchable `Error.EffectLogLimit` |
| Glob pattern length | `4,096` bytes | No | Raises bad-argument error |
| Glob brace alternatives | `64` per `{...}` group, no nesting | No | Raises bad-argument error |
| `mkdtemp` retries | `100` | No | Fails with `ErrorClass.exists` |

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
6. **Collection helpers:**
   - `choice(seq)`: `idx = nextIntRange(1, len)`; return `seq[idx]`.
   - `shuffle(seq)`: Fisher-Yates from `i = len` down to `2`: `j = nextIntRange(1, i)`, swap `seq[i]` and `seq[j]`. `choice`, `shuffle`, and `sample` all operate on raw table contents (`Table.length()`, `Table.get`, `Table.set`) without invoking `__index`/`__newindex`/`__len` metamethods, keeping them pure, non-reentrant, and free of yield/reentrancy hazards.
   - `sample(seq, k)`: partial Fisher-Yates over `1..#seq`. When `k * 4 >= #seq`, copies `#seq` `Value`s into a scratch buffer and runs `k` swaps; when `k * 4 < #seq`, tracks swapped indices in a sparse hash map so `r:sample(big_100k_array, 5)` runs in `O(k)` time and memory instead of `O(#seq)` (Rule #20).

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
  - Hidden method table `"@rng"` is registered in `base_natives` so restored `RngObject`s automatically get their metatable with zero extra keyframe fields (identical to `"@file"`).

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
  - Format 0 (`list` names / `glob` paths): `5 + 100,000 × (4 + 48)` = **5.2 MB**.
  - Format 1 (`list` `{ name, kind }`): `5 + 100,000 × (1 + 4 + 48)` = **5.3 MB**.
  - Format 2 (`walk` `{ path, kind, depth }`): `5 + 100,000 × (1 + 2 + 4 + 48)` = **5.5 MB**.
- **In `off` mode (normal CLI execution):** `EffectLog` is unused (**0 bytes** logged). The VM builds the Lua table straight from the host's sorted arena and frees the 6 MB scratch immediately.
- **In `record` mode:** `5.2–5.5 MB` exceeds the default `1 MiB` `Vm.effect_log_limit` and triggers the non-catchable `EffectLogLimit` error as designed (doc 65 §4.5). Users recording large-tree tools pass `--effect-log-limit 0` (or e.g. `--effect-log-limit 16777216`); debug sessions already set `effect_log_limit = 0`.

### 8.3 VM heap footprint (strings vs per-entry tables)

| Return shape (100,000 entries, 48 B avg) | VM objects allocated | Est. live heap | Notes |
| --- | --- | --- | --- |
| Array of strings (`glob`, `list` Q2-A) | 100,000 interned `String`s (~96 B each incl. header + intern slot) + 1 dense array `Table` (100k × 8 B `Value` = 0.8 MB) | **~11 MB** | Pre-sized array table (`newTableArray(count)`) → 0 rehashes |
| Array of `{ name, kind }` tables (`list` Q2-B) | +100,000 small hash `Table`s (`~270 B` each per `src/gc.zig:68`, `newTableSized(2)`) | **~38 MB** | 3.5× memory & GC sweep cost vs strings; kind strings (`"file"`, `"directory"`) are interned once (8 strings total) |
| Array of `{ path, name, kind, depth }` tables (`walk`) | 100k path `String`s + up to 100k name `String`s (many deduplicated by interning) + 100k 4-key `Table`s | **~45–50 MB** | Pre-sized with `newTableSized(4)`; still bounded and safe on 64 GB / typical laptops; `kinds` / `skip_hidden` / `glob` filter in the host *before* allocating Lua objects |

**Takeaway:** Filtering (`skip_hidden`, `kinds`, glob matching) MUST happen inside the host traversal before encoding or allocating Lua values, so `fs.glob("bench/**/*.{mah,lua}", nil, { skip_hidden = true })` in a repo with 100k `.zig-cache` files allocates only the ~80 matching strings, not 100k throwaway tables!

### 8.4 PRNG performance

- `HeapRng` is 48 bytes, zero child pointers, zero heap allocation on any draw (`float`, `int`, `bool`, `choice`, `shuffle`).
- `sample(seq, k)` uses a sparse swap map when `k * 4 < #seq`, giving `O(k)` time and memory instead of `O(#seq)`.
- `tools/fuzz_jit.mah` currently spends ~50–100 ms generating 300 programs in pure-mahina SplitMix64; native Xoshiro256++ eliminates the Lua-level PRNG overhead while keeping determinism across all tiers.

---

## 9. Testing and verification plan

- **Unit tests (Zig, `std.testing.allocator` leak-checked):**
  - `src/rng.zig`: pinned test vectors for Xoshiro256++ (`seedInt(0)` matches Zig's known vector, `seedBytes("abc")` pinned golden sequence), `[0, 1)` range invariants, full-64-bit `int(mininteger, maxinteger)` no-overflow, `sample` sparse vs dense equivalence, keyframe capture/restore round-trip (`v33`) and all-zero state rejection.
  - Glob matcher: `*`, `?`, `**` (leading, middle, trailing, zero segments), `[abc]`/`[!a-z]`, `{a,b}`, adversarial pathological pattern `a*a*a*a*...*b` (verify linear-time / bounded step count — countable proxy, Rule #22), invalid syntax rejection.
  - `fs` operations on temp directories: `exists`, `is_dir`, `stat` (follow vs no-follow), `list` sorted order, `walk` (`skip_hidden`, `kinds`, `max_depth`, `follow_symlinks = false` vs `true` with an actual symlink cycle), `glob`, `mkdir` (`parents = true/false`), `mkdtemp` (mode `0o700`, uniqueness), `chmod`, `remove_all` (non-empty nested tree, root symlink does not delete target, subdir symlink inside tree does not delete target, non-UTF-8 filename inside deleted tree).
  - Record/replay tests: record a script using every `fs.*`, `os.cpu_count`, and `math.rng` operation, **delete the entire temp tree**, then replay the effect log and assert byte-identical output, return values, and error messages; test `EffectLogLimit` hit on large listing; test `--lua-io-errors` mode pinning (`IoErrorModeMismatch`).
  - System-group & embedding tests: C API (`MH_SYSTEM_NONE` vs `MH_SYSTEM_FILES` vs `MH_SYSTEM_ENV`), Rust crate (`embed/rust`), wasm build (`zig build wasm`), custom host `fs` global with `files = false` + `package.loaded.fs` with `require("fs")`.
  - Scale test (`#[ignore]`-style / separate or countable-proxy unit test per Rule #22): 100,000-entry tree confirming entry cap, zero leaks, single `fs_list` effect, and bounded host allocations.
- **Inventory & tooling:**
  - Update `docs/lua-stdlib-inventory.csv` (Rule Z-5) with every added function.
  - Migrate `tools/lib/fs.mah` to use the new `fs.*` and `os.cpu_count()` (dropping `find`/`test -d`/`mkdir -p`/`mktemp -d`/`chmod`/`rm -rf`/`nproc` subprocesses) and migrate `tools/fuzz/` off `tools/fuzz/rng.mah`.

---

## 10. Phasing

1. **Phase 1 — Pinned PRNG core and `HeapRng` object.** `src/rng.zig`, `ObjectType.rng`, keyframe v33 (`schema/trace.json`, `src/keyframeser.zig`), `math.rng` (or `random.new`) + methods, `math.random` unified onto `src/rng.zig`, `tools/fuzz/rng.mah` migration, unit + keyframe + replay tests.
2. **Phase 2 — Host seam, effect-log v15, and OS backend.** `system.zig` (`ErrorClass` additions, `HostSystem.VTable` hooks), `function.zig` / `effectlog.zig` / `effectser.zig` (v15), `host_system.zig` (POSIX fd-relative & Windows reparse-safe implementations, `cpuCount`), `os.cpu_count()`.
3. **Phase 3 — `fs` stdlib module, glob matcher, and `pkg_resolve` wiring.** Pure glob matcher (`src/glob.zig`), `src/stdlib/fs.zig`, `pkg_resolve.builtin_modules` update, `docs/lua-stdlib-inventory.csv`, C/Rust/wasm embedding tests, `tools/lib/fs.mah` migration.
4. **Phase 4 — Scale, replay, and adversarial verification.** 100k-entry verification, symlink-cycle & TOCTOU tests, delete-before-replay parity tests, full gates (`just test`, `just hashgate`, `zig build wasm`, ReleaseSafe).

---

## 11. Questions

These are the genuine taste choices to settle before implementation.

### Q1. Module home for filesystem operations

- **Option A — New built-in `fs` module** (`fs.list`, `fs.walk`, `fs.glob`, `fs.stat`, `fs.exists`, `fs.is_dir`, `fs.mkdir`, `fs.mkdtemp`, `fs.chmod`, `fs.remove_all`). Matches `agent-ui`'s module name and `TODO.md`; reserves `"fs"` in `pkg_resolve.builtin_modules` (so `require("fs")` cannot load a local `fs.mah` without the `.mah` extension, and no `mahina.toml` dependency may be named `fs`).
- **Option B — Place on existing `os`** (`os.list`, `os.walk`, `os.glob`, `os.stat`, `os.exists`, `os.is_dir`, `os.mkdir`, `os.mkdtemp`, `os.chmod`, `os.remove_all`). Reserves no new built-in module name and keeps all filesystem helpers beside `os.remove`/`os.rename`/`os.getcwd`/`os.chdir`, at the cost of differing from `agent-ui`'s `fs.*` names.

### Q2. `fs.list(dir)` return shape

- **Option A — Array of entry name strings** (`{ "a.mah", "sub" }`). Matches `agent-ui`'s `fs.list`; ~11 MB live heap for 100k entries. Callers needing file kind call `fs.is_dir`/`fs.stat` or use `fs.walk(dir, { max_depth = 1 })`.
- **Option B — Array of `{ name, kind }` tables** (`{ { name = "a.mah", kind = "file" }, ... }`). Avoids extra `stat` syscalls when distinguishing files from directories; ~38 MB live heap for 100k entries; differs from `agent-ui`'s `fs.list`.
- **Option C — Strings by default, `{ details = true }` option** (or a companion `fs.entries(dir)`) for `{ name, kind }`. Keeps 1-arg `fs.list(dir)` identical to `agent-ui` while offering zero-extra-stat kinds when requested.

### Q3. `fs.mkdir(path [, opts])` default for missing parents

- **Option A — `parents = true` by default** (creates missing parents and succeeds if `path` is already a directory; `{ parents = false }` opts into strict single-level creation). Matches `mkdir -p` and `agent-ui`'s `fs.mkdir`/`fs.write`.
- **Option B — `parents = false` by default** (strict single-level creation; raises `not_found` on missing parent and `exists` if `path` exists; `{ parents = true }` opts into `mkdir -p`). Matches POSIX `mkdir(2)` and Python `os.mkdir`.

### Q4. `fs.remove_all(path)` when `path` does not exist

- **Option A — Idempotent no-op returning `false`** (returns `true` if `path` existed and was removed). Matches `rm -rf` and makes temp-dir cleanup in `finally`/teardown paths branchless.
- **Option B — Raises `not_found`** (consistent with `os.remove` and `fs.stat`; optional `{ missing_ok = true }` to suppress).

### Q5. Error convention for the new filesystem functions

- **Option A — Honour `--lua-io-errors`** (raise by default; return `nil, msg, code` under `--lua-io-errors`), matching `io`, `os`, and `aio`.
- **Option B — Always raise** (ignoring `--lua-io-errors`), matching `proc` and `agent-ui`'s `fs`, since these functions are mahina-native rather than Lua 5.4 compatibility surface.

### Q6. Non-UTF-8 filenames in `list` / `walk` / `glob`

- **Option A — Skip non-UTF-8 entries**, matching `os.environ()` skipping non-UTF-8 environment variables, so a directory with one stray non-UTF-8 file remains listable.
- **Option B — Fail the call with `ErrorClass.not_utf8`**, so no entry in a directory is ever silently omitted.

### Q7. Module home for seeded PRNG

- **Option A — `math.rng([seed])`** on the existing `math` table. Adds zero reserved built-in module names and sits beside `math.random` / `math.randomseed`.
- **Option B — New built-in `random` module** (`random.new([seed])`, plus optional module-level shortcuts). Cleaner standalone namespace; reserves `"random"` in `pkg_resolve.builtin_modules`.

### Q8. System group for `os.cpu_count()`

- **Option A — `env` group** (`MH_SYSTEM_ENV`), alongside `os.getenv`, `os.environ`, and `os.getcwd`. No change to `MH_SYSTEM_*` or `system.Groups` bit layout.
- **Option B — New `sys` group** using the 1 remaining spare bit in `system.Groups` (`packed struct(u8)`), so embedders can expose `env` without revealing host core count (or vice versa).
