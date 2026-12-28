# 96 — Regular expressions, argument parsing, and `mahina test` — Design

Status: draft, not yet implemented
Owner: sunny-salmon
Last updated: 2026-12-28

## Implementation status

Tracking the gap between this design and what is on master. Tick items as they
land; move whole phases to Done once everything inside them is checked.

### Done

_(nothing yet)_

### Outstanding

- [ ] **Q1–Q5 — taste and placement decisions** (§Questions): module name for
  regex, ASCII vs Unicode shorthand classes, home of `args`, visibility of the
  `testing` harness module, and default recording policy for `mahina test`.
- [ ] **Phase 1 — linear-time regex core (`src/regex/`)**: parser, syntax
  validation and compile limits, NFA bytecode compiler, PikeVM matcher,
  leftmost-first and UTF-8 code-point conformance suite, and pathological-input
  linear-step bounds tests (§1.3–§1.7).
- [ ] **Phase 2 — `regex` VM integration and keyframes**: `ObjectType.regex`,
  shared `vm.regex_metatable`, off-heap per-VM compiled-program LRU cache,
  `src/stdlib/regex.zig`, `pkg_resolve.builtin_modules` entry (if top-level),
  `schema/trace.json` `HeapRegex` + `regex_metatable_id`, `keyframeser.zig`
  capture/restore/recompile, `docs/lua-stdlib-inventory.csv` rows, 8-mode
  determinism and wasm tests (§1.6, §1.9).
- [ ] **Phase 3 — lazy DFA and literal prefix fast path**: bounded transient
  lazy DFA cache for `is_match` / match-window narrowing and fixed-prefix
  prefilter, verified output-identical to PikeVM across fuzz and corpus cases
  (§1.2, §1.3).
- [ ] **Phase 4 — `std/args` public interface**: evolve `tools/lib/args.mah` to
  the general-purpose `args` specification (subcommands, negatable/count flags,
  choices, custom converters, short-option bundling, structured `parse_argv`
  result without `_help` collision, spec validation, dynamic help wrapping) and
  migrate existing tools; publish as `std/args@1.0.0` once doc 92 Phase 5 lands
  (§2).
- [ ] **Phase 5 — `mahina test` CLI and harness**: embedded pure-mahina
  `testing` harness (`test`, `skip`, `ok`, `eq`, `ne`, `near`, `err`, `fail`,
  cycle-safe deep diff, `xpcall` + filtered `debug.traceback`), `src/test_cli.zig`
  discovery, child-process-per-file worker pool, `--filter`, `--jobs`,
  `--timeout`, `--fail-fast`, `--verbose`, `--list`, `--format json`, and repo
  tool tests running under `mahina test` (§3.1–§3.6).
- [ ] **Phase 6 — failure recordings and replay**: `mahina test --record`
  saving `.mahinaeff` + `run.json` on failure, `wasm_entry.zig` accepting
  recorded `system_groups` in `mahina_replay`, `mahina viz --replay <dir|eff>`
  opening directly on the failing safepoint, and `mahina dap` `effectsFile`
  replay launch (§3.7).
- [ ] **Defer — Unicode property classes (`\p{L}`, `\p{Nd}`, …)** in regex
  (v2; rejected cleanly in v1 so adding them later is non-breaking).
- [ ] **Defer — JIT trace recording for `regex.*`** (JIT work is on hold; regex
  calls stay ordinary native calls like `json.*`).

## Why this exists

Rewriting the repository's Python tooling in mahina exposed three general
language gaps recorded in `TODO.md` ("What the Python tools needed that mahina
lacks"):

1. **Regular expressions.** `string.*` provides Lua patterns only — no
   alternation (`|`), no non-capturing or named groups, no bounded quantifiers
   (`{m,n}`), and no word boundaries (`\b`). Log and metadata parsers
   (`tools/jit_board.mah`, `tools/glue-census.mah`, `tools/lib/corpus.mah`) had
   to hand-roll character scanners and multi-branch `string.match` loops.
2. **CLI argument parsing.** Every CLI tool (`tools/` and `bench/` have 11
   callers) relies on a repo-local `tools/lib/args.mah`, while external mahina
   scripts have only raw `arg[]`.
3. **A test runner.** Mahina scripts have `assert` and a 94-line
   `tools/lib/test.mah` invoked one file at a time from `justfile`, with no
   discovery, parallelism, isolation, filtering, structured diffs, or way to
   keep a deterministic recording of a failing test for `mahina viz` or
   `mahina dap`.

Per Rule Z-6, each of the three is designed as general language and toolchain
infrastructure, not around what this repository's scripts happen to need.

## Goals

- **Linear-time regexes:** every accepted pattern matches in `O(N * M)` time
  with bounded compile and match memory, full UTF-8 code-point indexing (doc
  06), and byte-identical determinism across CLI, embedding, and wasm.
- **Idiomatic argument parsing:** a general-purpose, pure-mahina parser with
  subcommands, clean pure/CLI separation, and zero VM bloat.
- **First-class `mahina test`:** zero-config discovery, OS-level file
  isolation, parallel execution, pinpoint failure locations with diffs, and
  optional deterministic recordings of failing tests that replay in `mahina viz`
  and `mahina dap`.

## Non-goals (v1)

- Backreferences, lookaround, recursive patterns, or possessive/atomic
  backtracking constructs in regex.
- JIT IR lowering for `regex.*` (ordinary native calls, like `json.*`).
- Test coverage instrumentation, snapshot-testing frameworks, or watch mode in
  `mahina test`.
- Shell completion generation in `args`.

---

## 1. Regular expressions

### 1.1 Built-in vs `std/*` package (doc 92)

Per doc 92 §9, packages — including `std/*` — are **pure mahina only** ("Only
`.mah`: packages are pure mahina"). Optional AOT compilation (doc 92 §10) is
Linux x86-64 only, does not yet support `require`, and is bypassed in replay,
debugging, and wasm. A `std/regex` package therefore forces a pure-mahina
implementation; a Zig implementation must be a built-in module in `libmahina`
(like `json`).

**Decision: built-in Zig module (`regex`, subject to Q1).**

Adding a top-level built-in name reserves it in `pkg_resolve.builtin_modules`
(`src/pkg_resolve.zig`), which means no project may use `regex` as a
`[dependencies]` short name and a local `regex.mah` requires explicit
`require("regex.mah")` (doc 92 §3, §5.2 rule 1–2). This is the same trade-off
already accepted for `json`, `proc`, and `aio`. Q1 puts the naming choice
(`regex` vs `re` vs `string.regex`) to review.

### 1.2 Why Zig, not mahina (speed analysis)

A micro-measurement on the existing `zig-out/bin/mahina` (Debug, 105 KiB ASCII
input) illustrates the gap before a real regex engine's overhead is even added:

| Workload (105 KiB ASCII) | tier-0 | `--jit-native` |
|---|---|---|
| `string.find` (`%d+`, 5,000 matches) | 5.8 ms (~18 MB/s) | 15.2 ms |
| Trivial 3-state loop in mahina (`string.codepoint`) | 206.3 ms (~0.5 MB/s) | 38.8 ms |

That 3-state loop is 35× slower than `string.find` in tier-0 even without the
work a real linear-time regex engine must do per character:

- **UTF-8 access:** mahina strings are code-point-indexed (`string.codepoint`
  scans from the start on non-ASCII strings unless iterated with `s:codes()`,
  and `s:encode()` allocates a full `N`-element table before matching begins).
  A Zig engine reads the interned `String.bytes()` slice directly with zero
  copying.
- **State-machine inner loop:** a PikeVM maintains two sparse-set thread lists,
  follows epsilon closures, copies capture slot arrays per live thread, and
  tests character-class range tables. That polymorphic bytecode dispatch is
  unfriendly to tracing JITs even when JIT is enabled, and CLI tools, tests,
  `wasm`, `mahina dap`, and replay all run on tier-0 without native JIT.
- **Real workloads:** tools such as `tools/jit_board.mah` scan tens of
  megabytes of disassembly and counter output. At ~0.1–0.3 MB/s in a pure
  mahina PikeVM, a 20 MiB scan takes over a minute; in Zig with a lazy DFA
  fast path over `[]const u8`, it takes tens of milliseconds.

### 1.3 Engine architecture, linear-time guarantee, and limits

The engine lives in a pure, host-free Zig package `src/regex/` (mirroring
`src/stdlib/pattern.zig`: no `Vm`, no `std.Io`, wasm32-freestanding clean) and
uses the standard RE2 / Rust `regex` two-tier linear-time design:

1. **Literal prefix prefilter** (when the compiled NFA begins with a fixed
   non-empty byte prefix): jump straight to candidate positions with
   `std.mem.indexOf`.
2. **Bounded lazy DFA** (Phase 3): determinizes NFA state sets on demand into a
   fixed-cap cache (default **256 KiB** per compiled program). Used for
   `is_match` and to locate `(match_start, match_end)` without tracking capture
   groups; when captures are requested, the DFA narrows the search to the exact
   matched window `[match_start, match_end]` and hands that slice to the
   PikeVM. If the DFA state cache fills, it flushes once; if it thrashes, the
   call falls back directly to the PikeVM. The cache is purely transient and
   never observable.
3. **Thompson NFA / PikeVM** (Phase 1, always the semantic oracle): simulates
   all active NFA threads in lockstep, one Unicode scalar value per step, using
   generation-stamped sparse sets for `O(1)` per-instruction deduplication.

**Worst-case complexity:** every accepted pattern matches in `O(N * M)`
time where `N` is the input byte length and `M` is the compiled NFA instruction
count. No backtracking engine exists anywhere in the stack.

**Hard compile and match limits** (untrusted patterns fail cleanly with a
catchable error, never OOM or stack overflow):

| Limit | Default cap | Enforced at |
|---|---|---|
| Pattern source length | 64 KiB | Compile |
| Nesting depth (parens / alternations) | 128 | Compile |
| Bounded quantifier upper bound (`{n,m}`) | 1,000 per quantifier | Compile |
| Compiled NFA instructions (`M`) | 16,384 | Compile (catches nested expansions like `(a{50}){50}`) |
| Capturing groups (`C`, excluding group 0) | 64 | Compile |
| PikeVM capture-slot budget (`M * (C + 1)`) | 262,144 slots (~2 MiB per thread list) | Compile |
| Lazy DFA cache size | 256 KiB (transient; falls back to PikeVM) | Match |

The `src/regex/` test suite asserts countable step bounds (`nfa_steps <= N * M`
— Rule #22, no wall-clock assertions) on classic catastrophic-backtracking
patterns such as `(a+)+b`, `(a|aa)+b`, and `a?^30 a^30`.

### 1.4 Syntax: supported and refused

Syntax is an RE2 / Rust `regex` subset. Because mahina has raw long strings
(`[[...]]`, `[=[...]=]`), regex literals need no double-escaping of
backslashes.

**Supported:**

| Construct | Meaning |
|---|---|
| Literal UTF-8 characters | Match exact Unicode scalar value |
| Metacharacter escapes | `\. \* \+ \? \( \) \[ \] \{ \} \| \^ \$ \\` |
| Control / scalar escapes | `\n \r \t \f \v \0`, `\xHH` (ASCII `0x00..0x7F`, matching doc 06 S-B), `\u{H...}` (`0..0x10FFFF`, surrogates refused) |
| `.` | Any single Unicode scalar value except `\n` (or including `\n` under `s`) |
| `A\|B` | Ordered alternation (leftmost-first, §1.7) |
| `*`, `+`, `?`, `{n}`, `{n,}`, `{n,m}` | Greedy quantifiers (`m >= n`, `n, m <= 1000`) |
| `*?`, `+?`, `??`, `{n}?`, `{n,}?`, `{n,m}?` | Lazy (non-greedy) quantifiers |
| `(...)` | Numbered capturing group (1-based, ordered by opening `(`) |
| `(?:...)` | Non-capturing group |
| `(?<name>...)` | Named capturing group (`[A-Za-z_][A-Za-z0-9_]*`; also gets its sequential number; duplicate names refused) |
| `(?ims)`, `(?-ims)`, `(?ims:...)` | Inline flags: `i` case-insensitive, `m` multiline `^`/`$`, `s` dotall `.` |
| `[abc]`, `[^abc]`, `[a-z]`, `[α-ω]` | Character class over Unicode scalar values (`lo <= hi`; supports escapes and shorthands inside) |
| `\d`, `\D`, `\w`, `\W`, `\s`, `\S` | Digit, word, whitespace shorthands and complements (ASCII vs Unicode default is Q2) |
| `^`, `$` | Start/end of subject (or start/end of line under `m`, matching `\n`) |
| `\A`, `\z` | Always start/end of subject, ignoring `m` |
| `\b`, `\B` | Word boundary / non-word boundary (defined consistently with `\w`) |

**Explicitly refused (compile error naming the construct and character offset):**

- Backreferences (`\1`..`\9`, `\k<name>`) — breaks linear-time guarantee.
- Lookahead and lookbehind (`(?=...)`, `(?!...)`, `(?<=...)`, `(?<!...)`).
- Possessive quantifiers (`*+`, `++`, `?+`) and atomic groups (`(?>...)`).
- Conditionals, recursion (`(?R)`), `\K`, `\G`, POSIX collating/equivalence
  classes (`[.ch.]`, `[=a=]`).
- Unescaped malformed quantifiers (`*a`, `a**`, `{,3}`, `{5,2}`, unclosed `{`
  without a valid quantifier).
- Unrecognized `\letter` escapes (e.g. `\q`, `\p`, `\P`) — refused loudly so
  typos never match literals and future `\p{...}` support stays non-breaking.
- Surrogate code points (`U+D800..U+DFFF`) or values above `U+10FFFF` in
  `\u{...}`, and bytes `>= 0x80` in `\xHH` (consistent with doc 06 S-B).

### 1.5 Unicode semantics (doc 06 alignment)

Mahina strings are valid UTF-8 with 1-based **code-point** indexing (doc 06).

- **Indices:** `init`, `m.start`, `m.finish`, and capture spans are 1-based
  code-point indices, inclusive `[start, finish]`, with an empty match at
  position `p` reporting `start = p, finish = p - 1` (identical to
  `string.find`), so `s:sub(m.start, m.finish)` always equals `m.text` and
  never splits a UTF-8 sequence.
- **Fast index conversion:** `String.header.flags.str_ascii` (doc 28 §2) lets
  ASCII strings use byte offsets directly in `O(1)`. For non-ASCII strings,
  `init` is converted char→byte once, and `matches`/`replace`/`split` maintain
  a monotonic `(byte_pos, cp_pos)` cursor as matches advance so reporting all
  matches over a string stays `O(N)` total, never `O(N^2)`.
- **Matching unit:** `.` and `[...]` match whole Unicode scalar values (unlike
  Lua patterns' ASCII bracket-set caveat in doc 06 S-D).
- **Case folding (`i` / `(?i)`):** uses simple (1:1) Unicode case equivalence
  derived from the already-vendored `vendor/ucd/16.0.0/UnicodeData.txt` (shared
  with `src/gen/unicode_case.zig`, doc 06 S-C). Whenever a pattern compiles or
  matches with `i` active (pinned unconditionally whenever `i` is enabled, so
  effect logs never depend on whether a non-ASCII character happens to appear
  in the input), the VM calls `interp.noteUnicodeVersion(vm)`,
  pinning the `unicode_version` session effect (16.0.0) so replay stays
  byte-identical across future Unicode upgrades. Patterns without `i` (and with
  ASCII shorthands under Q2 option A) emit **zero** effects.

### 1.6 API, representation, caching, and keyframes

#### API surface

Both compiled regex objects and one-shot module convenience functions are
provided. Module functions accept either a pattern string (using the VM's
internal compiled-program cache) or an already-compiled `Regex` value; optional
`flags` (`"i"`, `"m"`, `"s"`) is passed to `regex.compile(pat [, flags])` (or
inline via `(?ims)` in one-shot calls).

```lua
-- Compilation & utilities
local re = regex.compile(pattern [, flags])  -- raises on syntax/limit error
local esc = regex.escape(str)                -- escapes regex metacharacters
local ok = regex.is_regex(v)                 -- boolean

-- Methods on `re` (and one-shot `regex.<op>(pat, s, ...)` equivalents)
re:is_match(s [, init])          --> boolean
re:find(s [, init])              --> Match | nil
re:match(s [, init])             --> captures... | full_match | nil  (like string.match)
re:matches(s [, init])           --> iterator yielding Match tables
re:replace(s, repl [, limit])    --> new_string, count
re:split(s [, limit])            --> { string, ... }

-- Inspection
re:pattern()                     --> string (original source)
re:flags()                       --> string (canonical sorted flags, e.g. "im")
re:group_names()                 --> { string, ... } (in group-index order)
tostring(re)                     --> "regex(...)" (deterministic; no pointer)
```

**`Match` table shape** (plain mahina table, no hidden state):

```lua
{
    start  = 5,              -- 1-based code-point start
    finish = 12,             -- 1-based code-point inclusive end (start - 1 if empty)
    text   = "args=\"1 2\"", -- matched substring
    groups = { "args", "1 2", nil }, -- 1..C captured strings (nil if group did not match)
    named  = { key = "args", val = "1 2" }, -- name -> string (absent/nil if unmatched)
    spans  = { { 5, 8 }, { 11, 13 }, nil }, -- 1..C {start, finish} pairs (nil if unmatched)
}
```

Separating `groups`, `named`, and `spans` from `start`/`finish`/`text` means a
named capture called `(?<start>\d+)` or `(?<text>.*)` can never collide with
metadata fields, and optional alternation branches such as
`m.groups[2] or m.groups[3]` work idiomatically.

- **`re:match(s [, init])`** mirrors `string.match`: unanchored search from
  `init`, returning the capture values `1..C` (each `string` or `nil`) if the
  pattern has capturing groups, or the full matched string if `C == 0`, or
  `nil` on no match.
- **`re:replace(s, repl [, limit])`**:
  - `repl` string: `$0` / `${0}` (full match), `$1`..`$64` / `${n}` (numbered
    group), `$name` / `${name}` (named group), `$$` (literal `$`). An
    unmatched group expands to `""`. An out-of-range group number, unknown
    group name, or malformed `$` escape raises a catchable error (never
    silently passes through).
  - `repl` function: called as `repl(m)` with the `Match` table via the VM's
    reentrant activation-frame machinery (same yield/keyframe contract as
    `string.gsub`, doc 68 §7.4). Returning a string or number replaces the
    match; returning `nil` or `false` keeps the original match text unchanged;
    any other return type raises.
  - `limit`: optional non-negative integer (`0` performs no replacements and
    returns `s, 0`).
- **`re:split(s [, limit])`**: returns an array of pieces between consecutive
  matches of `re:matches(s)`. When `limit` (positive integer) is given, at most
  `limit` pieces are returned, with the final piece holding the unsplit
  remainder.

#### Holding, caching, and keyframes

- **GC object (`ObjectType.regex`):** a compiled regex is a dedicated immutable
  GC heap object (`src/regex_obj.zig`, embedded `GcHeader`, `type(re) ==
  "userdata"`, matching `file` and `host` in `src/value.zig:241`). It holds:
  - `pattern: *String` (interned; traced by `gc.blacken`),
  - `flags: Flags` (packed `u8`),
  - `program: *CompiledProgram` (ref-counted, off-heap Zig struct holding NFA
    bytecode, capture-name table, literal prefix, and optional transient
    `*LazyDfa`; freed when its last owner drops on GC sweep or cache eviction).
  A shared `vm.regex_metatable` (with `__index = vm.regex_methods`,
  `__tostring`, `__metatable = "regex"`) is installed on VM init, mirroring
  `vm.file_metatable` (`src/keyframeser.zig:657,1823`).
- **One-shot cache (unobservable to GC and keyframes):** `Vm` owns a fixed-size
  off-heap LRU cache (64 entries, ~256 KiB total program cap) mapping
  `(pattern_bytes, flags)` to ref-counted `*CompiledProgram`. Because cache
  entries are **not** GC objects, hits, misses, and evictions never touch
  `GcHeader.id`, `next_obj_id`, `next_display_number`, GC sweep thresholds, or
  snapshot bytes. `regex.compile` still allocates a fresh GC `Regex` shell
  (deterministic `GcHeader.id`), sharing the underlying immutable
  `*CompiledProgram` when present in cache.
- **Keyframes (`schema/trace.json`):** bumps `SnapshotFile` version; `HeapRegex`
  serializes **only** `{ pattern_id: u32, flags: u8 }` (5 bytes), and `Keyframe` adds
  `regex_metatable_id: u32` (exact mirror of `file_metatable_id`). Neither the
  compiled NFA bytecode nor the lazy DFA cache nor the VM's one-shot LRU cache
  is serialized. On restore, `keyframeser` resolves `pattern_id` to the
  restored interned `*String` and recompiles `(pattern, flags)` deterministically
  (rejecting invalid patterns/flags on malformed snapshots). Changing internal
  NFA instruction layout in future mahina releases never invalidates old
  keyframes.
- **Iterators (`re:matches(s, init)`):** state is stored in a plain serializable
  table (or small closure over `(re, s, next_byte, next_cp, prev_nonempty_end)`),
  just like `string.codes` and `string.gmatch`, so an active `for m in
  re:matches(s)` loop survives keyframe capture and restore mid-iteration.

### 1.7 Leftmost and greedy semantics (table of cases)

One fixed semantics everywhere: **Perl / RE2 leftmost-first** (ordered
alternation), never POSIX leftmost-longest.

1. **Leftmost start wins:** among all positions `>= init` where the pattern can
   match, pick the smallest start position.
2. **Ordered alternation:** at `A|B`, `A` has strictly higher priority than `B`
   even if `B` produces a longer match.
3. **Greedy vs lazy:** greedy quantifiers try another repetition before
   exiting; lazy quantifiers try exiting before repeating. Both remain
   subordinate to leftmost start.
4. **Repeated groups:** `(X)+` records the span of the **last** matched
   iteration of `X`.
5. **Global iteration (`matches`, `replace`, `split`) empty-match rule:**
   matches the Lua `string.gsub` / Go `regexp` / RE2 rule. After a non-empty
   match `[s, e)`, the next search starts at `e` and **suppresses** an empty
   match `[e, e)` immediately at `e` (advancing one code point before
   searching again). After any empty match `[p, p)`, the next search starts at
   `p + 1` (one whole Unicode code point forward).

| Pattern | Subject | Operation | Result | Rule exercised |
|---|---|---|---|---|
| `a\|ab` | `"ab"` | `find` | `"a"` (`1..1`) | Left branch beats longer right branch |
| `ab\|a` | `"ab"` | `find` | `"ab"` (`1..2`) | Alternation order |
| `a\|b` | `"ba"` | `find` | `"b"` (`1..1`) | Leftmost start beats earlier branch |
| `a.*b` | `"axbxb"` | `find` | `"axbxb"` (`1..5`) | Greedy takes longest |
| `a.*?b` | `"axbxb"` | `find` | `"axb"` (`1..3`) | Lazy takes shortest from leftmost start |
| `a.*?b` | `"aaxb"` | `find` | `"aaxb"` (`1..4`) | Leftmost start (`1`) beats shorter match at `2` |
| `(a\|b)+` | `"ab"` | `find` | `text="ab"`, `groups={"b"}` | Repeated capture keeps last iteration |
| `(\w+)=(?:"([^"]*)"\|(\S+))` | `'k="v 1"'` | `find` | `groups={"k", "v 1", nil}` | Unmatched branch is `nil` |
| `a*` | `"ab"` | `replace(_, "X")` | `"XbX"` (count 2) | Empty match at end of non-empty `"a"` suppressed |
| `a*` | `"bb"` | `replace(_, "X")` | `"XbXbX"` (count 3) | Empty matches advance by 1 code point |
| `""` | `"ab"` | `split` | `{"", "a", "b", ""}` | Pieces between empty matches at 1, 2, 3 |
| `,` | `"a,b,"` | `split` | `{"a", "b", ""}` | Trailing delimiter yields trailing empty piece |
| `é` | `"café"` | `find` | `start=4, finish=4` | 1-based code-point index (`"café":sub(4,4) == "é"`) |
| `(?m)^b$` | `"a\nb\nc"` | `find` | `"b"` (`3..3`) | Multiline anchors match around `\n` |
| `(?m)\Ab\z` | `"a\nb\nc"` | `find` | `nil` | `\A`/`\z` ignore `m` |
| `\bfoo\b` | `"foobar foo"` | `find` | `"foo"` (`8..10`) | Word boundary at space and end of subject |

### 1.8 Relation to Lua patterns

Keeping both engines understandable requires a crisp boundary:

| Axis | Lua patterns (`string.*`) | Regular expressions (`regex.*`) |
|---|---|---|
| Escape prefix | `%` (`%d`, `%a`, `%.`, `%1`) | `\` (`\d`, `\w`, `\.`, `$1` in replace) |
| Features | Simple classes, `%b()`, `%f[]`, plain `find(..., true)` | Alternation `\|`, `(?:...)`, `(?<name>...)`, `{m,n}`, `\b`, `(?ims)` |
| Complexity | Backtracking (bounded by `max_depth = 200`) | Guaranteed linear `O(N * M)` |
| JIT status | Recorded natively (`sfindp`/`smatch`/`sgmatch`) | Ordinary native calls |
| Best for | Quick literal/simple scans, hot JIT loops | Parsing, alternation, named captures, untrusted patterns |

Neither engine borrows syntax from the other: `string.*` stays unchanged, and
`regex.*` rejects Lua `%` classes. Documentation states the rule in one line:
use `string.*` for simple patterns and literal substrings; use `regex.*`
whenever you want alternation, groups, word boundaries, or linear-time safety.

### 1.9 Determinism, embedding, wasm, and cost

- **Determinism and replay:** pure function of `(pattern, flags, subject,
  init)`. Zero host effects for case-sensitive patterns (and ASCII shorthands);
  `(?i)` (or Unicode shorthands under Q2 option B) pins the existing
  `unicode_version` effect via `interp.noteUnicodeVersion(vm)`. Keyframes carry
  only `(pattern_id, flags)` and recompile identically.
- **Embedding and wasm:** `regex` belongs to the **core** tier (no
  `system_groups` gate; always available in CLI, C/Rust embedding, and
  `wasm32-freestanding`). No new C/Rust FFI functions are required beyond
  standard VM values.
- **Cost:** ~1,800–2,500 lines of pure Zig (`src/regex/` + `src/stdlib/regex.zig`),
  ~25–45 KiB stripped binary / wasm size (plus ~15 KiB if Unicode `\w`/`\d`/`\s`
  range tables are included under Q2 option B). Zero runtime cost for programs
  that never call `regex`.

---

## 2. Argument parsing

### 2.1 Placement: `std/args` package vs built-in vs repo-local

Three homes are possible for `tools/lib/args.mah`:

1. **First `std` package (`std/args` on gothab.io, recommended):**
   - Argument parsing is ~400–500 lines of pure mahina, runs once at CLI
     startup over a few dozen tokens (microseconds), and needs no Zig speed or
     host seams.
   - Fits doc 92 §9 ("packages are pure mahina") and dogfoods `mahina add args`
     → `std/args`.
   - Claims **zero** names in `pkg_resolve.builtin_modules` (`args` is a very
     common local module and variable name).
   - Adds **zero** bytes to `libmahina`, wasm, or the snapshot schema.
   - *Staging:* until doc 92 Phases 4–5 (download/install/publish) ship, the
     source lives in this repo (`tools/lib/args.mah` or a `path:` package),
     evolving to the public v1.0 interface below so it can be published as
     `std/args@1.0.0` as soon as the registry is live.
   - *Trade-off:* a standalone one-file script with no `mahina.toml` cannot
     `require("args")` from `std/args` without creating a manifest and running
     `mahina install`.
2. **Built-in module (`cli` or `args`):** works in manifest-free scripts, but
   permanently claims a top-level name in `pkg_resolve.builtin_modules` (doc 92
   §3), adds embedded code to `libmahina`/wasm (where game hosts and browsers
   have no CLI argv), and couples API iteration to mahina binary releases.
3. **Keep repo-local (`tools/lib/args.mah`):** avoids all commitment, but
   leaves external mahina users with only raw `arg[]` (violating Rule Z-6's
   general-value principle).

Placement is listed neutrally as **Q3** in §Questions; the interface below
applies identically whether it ships as `std/args` or as a built-in.

### 2.2 General-purpose public interface

`tools/lib/args.mah` already gets the two most important things right: a
declarative `spec` table and a strict split between pure parsing (`parse_argv`,
`format_help`) and the CLI wrapper (`parse`). To serve external scripts (not
just this repo's tools), v1 closes the concrete gaps in the current file:

- **No `_help` sentinel collision:** `parse_argv` currently returns
  `{ _help = true }, nil`, colliding with any option named `_help`. Instead,
  `parse_argv(spec, argv)` returns a discriminated result table:
  - `{ ok = true, values = opts, command = sub_name, sub = sub_values }`
  - `{ ok = false, kind = "help" | "version" | "error", message = text }`
  (`parse(spec [, argv])` prints `message` to stdout/stderr and calls
  `os.exit(0)` for help/version or `os.exit(2)` for errors.)
- **Subcommands:** `spec.commands = { build = { ... }, test = { ... } }` with
  per-subcommand options, positionals, nested subcommands, and `<prog> <cmd>
  --help`.
- **Option kinds and features:**
  - `kind = "flag"` (boolean; optional `negatable = true` adds `--no-<name>`
    automatically when `default = true`),
  - `kind = "count"` (increments integer on each occurrence, e.g. `-v -v` or
    `-vv` → `2`),
  - `kind = "value"` (default; accepts `--opt val`, `--opt=val`, `-o val`,
    `-o=val`; optional `nargs = N` for fixed multi-value options such as
    `--compare BASE NEW`, working on short flags too),
  - `kind = "append"` (repeatable; collects a list of converted values).
  - Short-only options allowed (`short = "-v"` without requiring `flag`);
    bundled boolean/count short flags (`-abc`, `-vv`).
  - `required = true` on options (not only positionals).
  - `choices = { "t0", "trace", "jit" }` validation on options and positionals.
  - `type = "string" | "int" | "number" | fn(raw) -> val, err` (custom
    converters).
  - Optional `spec.version` enabling `-V` / `--version`.
  - `--` ends option parsing; remaining tokens go to positionals (so negative
    values like `-- -5` work unambiguously).
- **Spec validation:** invalid specs (missing `name`, duplicate flags, unknown
  `kind`, `rest = true` on a non-final positional, invalid flag prefix) raise
  an immediate error on the caller rather than misbehaving on specific `argv`.
- **Help layout:** `format_help(spec [, command_path])` computes column widths
  dynamically (capped at 28 columns, wrapping long option labels onto the next
  line instead of colliding past 22 chars), lists `default` and `choices` when
  set, and renders subcommands in sorted order.

```lua
local args = require("args")

local opts = args.parse({
    prog = "mytool",
    version = "0.1.0",
    description = "Example CLI tool.",
    options = {
        { flag = "--verbose", short = "-v", name = "verbose", kind = "count", help = "increase verbosity" },
        { flag = "--color", name = "color", kind = "flag", default = true, negatable = true, help = "color output" },
        { flag = "--mode", name = "mode", choices = { "fast", "safe" }, default = "fast", help = "execution mode" },
    },
    commands = {
        run = {
            description = "Run a target.",
            positionals = {
                { name = "files", rest = true, help = "input files" },
            },
        },
    },
})
```

### 2.3 Determinism, embedding, wasm, and cost

- **Determinism and replay:** `parse_argv` and `format_help` are pure mahina
  over strings and tables (zero effects, zero host access). `parse` uses only
  `arg`, `io.stdout`, `io.stderr`, and `os.exit`, all already recorded and
  replayed by mahina's effect log.
- **Embedding and wasm:** works unmodified in embedded hosts and wasm (calling
  `parse_argv` with an explicit `argv` table works even under `--system none`).
- **Cost:** ~450 lines of pure `.mah`; zero binary/wasm/schema cost as
  `std/args` (~12 KiB embedded source if chosen as a built-in under Q3).

---

## 3. A test runner (`mahina test`)

### 3.1 Split between CLI (Zig) and mahina code

The boundary follows the same pure-core / CLI-shell split as `mahina fmt` (doc
83):

| Responsibility | Home | Why |
|---|---|---|
| CLI flags (`--filter`, `--jobs`, `--timeout`, `--record`, `--format`, …) | Zig CLI (`src/test_cli.zig` via `main.zig`) | Subcommand dispatch (`mahina test`), process exit codes, OS signals |
| Test file discovery (sorted directory walk, skip list, symlink handling) | Zig CLI (`src/test_cli.zig`) | Reuses `fmt_cli.zig`'s exact filesystem walk conventions |
| Worker pool, OS process isolation, per-file timeouts, output serialization | Zig CLI (`src/test_cli.zig`) | Spawns `mahina test --worker ...` child processes with process-group kill |
| Recording management (`.mahinaeff` + `run.json`), `viz --replay` / `dap` replay | Zig CLI / `viz_server.zig` / `dap/adapter.zig` | Owns effect serialization and replay entry points |
| Test registration (`test`, `skip`), assertions (`ok`, `eq`, `ne`, `near`, `err`, `fail`), cycle-safe deep diff, `xpcall` + traceback filtering | Pure mahina (`src/test_harness.mah`, embedded via `@embedFile`) | Idiomatic mahina value inspection, table diffing, zero C/Zig glue for user assertions |

### 3.2 Finding tests

`mahina test [options] [paths...]`

- **Default path:** `.` when no paths are passed.
- **Explicit file:** any regular file named on the command line is run as a
  test file regardless of its filename (supports `.mah` and `.lua`).
- **Directory walk:** recursive, lexicographically sorted (deterministic file
  order), skipping symlinks (with a stderr note if explicitly named) and the
  fixed skip list shared with `mahina fmt` (`.git`, `zig-out`, `.zig-cache`,
  `node_modules`, `target`, plus dot-prefixed hidden directories).
- **Filename convention inside walked directories:** matches `*_test.mah` and
  `test_*.mah` (covering both Go/Zig/Rust-style suffixes and this repo's
  existing `tools/test_*.mah` files, while skipping plain `.lua` compiler/JIT
  fixture scripts under `tests/`).
- **Project resolution (doc 92):** each worker loads the nearest `mahina.toml`
  / `mahina-packages.lock` via `src/pkg/project.zig`, exactly like
  `mahina <script>`, so tests can `require` the project's modules and
  dependencies without `package.path` hacks.

### 3.3 Authoring API and module visibility

A test file registers cases through the `testing` harness module — no trailing
`T.run()` call is needed when run by `mahina test`:

```lua
local t = require("testing")

t.test("parses key=value pairs", function()
    t.eq(parse("a=1"), { a = "1" })
    t.ne(parse("a=1"), { a = "2" })
    t.ok(true)
    t.near(0.1 + 0.2, 0.3, 1e-9)
    t.err(function() parse("") end, "empty")
end)

t.skip("requires network", function()
    -- registered as skipped; body does not run
end)
```

Assertions:

- `t.ok(cond [, msg])` — fails if `cond` is falsy.
- `t.eq(actual, expected [, msg])` — deep structural equality on tables
  (handles cycles, mixed array/hash keys, `NaN` inequality, distinct int/float
  handling matching mahina `==` with type noted if mismatching, and formats a
  compact diff on failure).
- `t.ne(actual, unexpected [, msg])` — fails if deeply equal.
- `t.near(actual, expected, tol [, msg])` — fails if `math.abs(actual -
  expected) > tol` or either is NaN.
- `t.err(fn [, substr_or_re [, msg]])` — calls `fn()` under `pcall`; fails if
  it succeeds or if the error string does not match the optional substring (or
  compiled `Regex`).
- `t.fail(msg)` — unconditional failure.
- `t.skip(name, fn)` (or `t.skip(reason)` called inside a test body) — marks
  the case skipped without failing the suite.

**Module visibility and doc 92 name reservation (Q4):**

- **Option A — built-in module `testing`:** embedded in `libmahina` and listed
  in `pkg_resolve.builtin_modules`. Claims the name `testing` globally (users
  cannot name a `[dependencies]` key `testing` and must write
  `require("testing.mah")` for a local file of that name). In return,
  `mahina foo_test.mah` works directly (running registered cases at chunk exit
  via a small finalizer or explicit `t.run()`), LSP resolves `require("testing")`
  automatically, and `mahina viz` / `mahina dap` replay test files with zero
  special preloading.
- **Option B — runner-preloaded `testing`:** injected into
  `package.preload["testing"]` only by `mahina test` (and replay mode). Claims
  **no** name in `pkg_resolve.builtin_modules`, at the cost that plain
  `mahina foo_test.mah` does not work without `mahina test`, and `lsp`, `viz`,
  and `dap` must recognize test-mode preloading.

Both options are presented neutrally in Q4.

### 3.4 Isolation and parallelism

**Between test files: one child `mahina` process (fresh VM) per file.**

An in-process worker-thread pool with one `Vm` per thread is **not** sound in
mahina today:

- `RealSystem` (`src/host_system.zig:144,168,1141`) shares the OS process
  working directory (`Io.Dir.cwd()`). Any test calling `os.chdir` would corrupt
  relative file opens and `require`s in every concurrent test file.
- A hung test (infinite loop or blocked `proc.run`) cannot be safely cancelled
  on a thread without leaking or corrupting process heap; a child process in
  its own process group can be cleanly terminated (`SIGTERM`, 500 ms,
  `SIGKILL`), reaping all grandchildren (`proc_host.zig`).
- A panic or crash in one test file must report as a single failed file, never
  abort the rest of the suite.

Each worker is spawned from the running executable (`selfExePath`) via an
internal hidden flag (`mahina test --worker ...`) communicating structured
JSON-lines events (case start/pass/fail/skip, captured output, failure location,
recording metadata) over a dedicated pipe while capturing the test's own stdout
and stderr separately.

- **Parallelism:** bounded worker pool sized to `-j N` (default: host CPU
  count; `-j 1` runs serially). Process spawn overhead on Linux is ~1–3 ms per
  file.
- **Within a file:** cases run sequentially in registration order inside that
  file's fresh VM, sharing top-level `local` helpers and read-only fixtures. If
  a test calls `os.exit` or panics, the parent reports the remaining cases in
  that file as aborted/failed without affecting other files.

### 3.5 Output, filters, and exit codes

**Flags:**

| Flag | Meaning |
|---|---|
| `-f, --filter <substr>` | Run only cases whose `<file>::<case>` contains `<substr>` (repeatable = OR) |
| `-j, --jobs <N>` | Max concurrent test files (default: CPU count) |
| `--timeout <secs>` | Per-file timeout in seconds (default: `60`, `0` = unlimited) |
| `-x, --fail-fast` | Stop launching new files and remaining cases after the first failure |
| `-v, --verbose` | Print every case with duration and show captured stdout/stderr even on pass |
| `--list` | Print discovered files (or matched cases with `--filter`) without running |
| `--format <text\|json>` | Human summary (default) or newline-delimited JSON events for CI / editors |
| `--record` | Record runs in effect-record mode; keep recordings on disk for failures (§3.7) |
| `--record-dir <dir>` | Where failure recordings are written (default: `.mahina-test-recordings`) |
| `--trace`, `--jit-native`, `--system <groups>` | Forwarded to every worker VM |

**Output:**

- Parallel workers buffer their per-file results; the parent writes each
  completed file's output atomically so lines never interleave.
- In default `text` mode, passing files print a compact line (`PASS
  tools/test_hashgate.mah (14 tests, 0.12s)`), suppressing the tests' own
  `print()` output; failing cases print the full failure block and any captured
  stdout/stderr.
- Final summary line: `42 passed, 1 failed, 2 skipped (5 files in 0.84s)`.

**Exit codes** (matching `main.zig` and `fmt_cli.zig`):

- `0` — at least one test ran and zero failed/crashed/timed out.
- `1` — one or more tests failed, crashed, timed out, or zero tests matched
  (catching typos in `--filter` or empty directories).
- `2` — invalid CLI flags or unreadable/missing explicit path.

### 3.6 Failure locations and diffs

Today `tools/lib/test.mah` wraps cases in `pcall`, losing the call stack when a
failure happens inside a helper. The harness instead runs every case via
`xpcall(case.fn, capture_traceback)`:

1. Assertions call `error(structured_err, 2)` (so the fault location points at
   the user's assertion line, not inside `testing.eq`).
2. `capture_traceback` invokes `debug.traceback` **before** stack unwind
   (`src/stdlib/debug.zig:10`) and strips the trailing harness runner frames,
   keeping only user frames from the failing expression up to the test body.
3. The CLI prints:
   - `FAIL tools/test_hashgate.mah :: bytes.equal`
   - `  at tools/test_hashgate.mah:25` (plus the source line read from disk
     when available, so editors like Zed jump directly on click)
   - structured message (for `t.eq`: expected vs actual, with cycle-safe
     pretty-printing and a line/key diff for multiline strings or tables)
   - filtered stack traceback whenever depth > 1 (helper or code-under-test
     error)
   - captured stdout/stderr if non-empty.

### 3.7 Recording failing tests for `mahina viz` and `mahina dap`

Because mahina's deterministic effect log (doc 04) and time-travel debugger
(doc 86) already exist, `mahina test` can preserve the **exact failing run** —
including flaky failures caused by `clock`, `random`, `os.getenv`, files, or
`proc.run` — for offline time-travel inspection.

**How recording works:**

1. When recording is enabled (`--record`, or default if Q5 chooses option B),
   each worker starts its VM in `effect_mode = .record` with an effect-log cap
   (default 16 MiB, configurable via `--effect-log-limit`).
2. Passing files discard their in-memory effect log — zero disk writes on a
   green run.
3. On any failure in a file, the worker writes a recording directory under
   `<record-dir>/<sanitized-file>/`:
   - `effects.mahinaeff` — standard binschema `EffectFile` (`src/effectser.zig`).
   - `run.json` — metadata: `{ schema: 1, file, cwd, argv, system_groups,
     failed_cases: [{ name, start_safepoint, fail_safepoint, message }],
     mahina_version }`.
4. The failure output prints the exact commands to inspect it:
   ```text
     recording: .mahina-test-recordings/tools_test_hashgate/
     replay in viz: mahina viz --replay .mahina-test-recordings/tools_test_hashgate
     debug in DAP:  set "effectsFile": ".mahina-test-recordings/tools_test_hashgate/effects.mahinaeff"
   ```
5. **Unrecordable operations (doc 75 Q1):** `proc.spawn` and `inherit` stdio
   cannot be recorded ("a recording never contains something unreplayable").
   Under `--record`, hitting one raises the standard record-mode error naming
   the unrecordable call (and under Q5 option B's best-effort default, the
   worker re-runs the file unrecorded and notes `"not recorded: uses
   proc.spawn"`).

**General replay additions needed in `mahina viz` and `mahina dap` (Phase 6):**
These are general features useful for any `mahina --emit-effects` run, not
test-specific hacks (Rule Z-6):

- **`wasm_entry.zig` (`mahina_replay`):** currently hardcodes
  `playground_groups` (`clock,random`, line 547). Extend it to accept the
  recorded `system_groups` bitmask (so object IDs match the CLI run; `.replay`
  never calls host syscalls even when `files`/`os`/`proc` natives are
  installed) and optional `PackageMap` metadata (doc 92 Phase 1) for multi-file
  projects.
- **`mahina viz --replay <recording-dir | effects.mahinaeff>`** (`src/viz_server.zig`,
  `src/main.zig`): serves the project sources plus the saved `.mahinaeff` and
  `run.json` (`fail_safepoint`), opening the browser visualiser directly in
  step-replay mode positioned on the failing assertion.
- **`mahina dap` (`src/dap/adapter.zig`):** add an optional `effectsFile` (and
  `stopAtSafepoint`) field to `LaunchConfig`. When set, the adapter runs
  `Session` in `.replay` mode over the saved `EffectLog` (reusing doc 86 P4's
  keyframe/history replay engine) to the failure stop, enabling `stepBack`,
  `reverseContinue`, variable inspection, and `evaluate` over the recorded
  failure without re-running any external side effects.

### 3.8 Determinism, embedding, wasm, and cost

- **Determinism and replay:** `testing` is pure mahina (zero host effects).
  The runner executes files in deterministic sorted discovery order for
  reporting; parallel execution affects only wall-clock completion time, not
  assertions or saved recordings. A saved failing-test recording replays
  byte-identically on CLI, DAP, and wasm.
- **Embedding and wasm:** `mahina test` is a CLI subcommand (`src/test_cli.zig`,
  like `fmt_cli.zig` and `viz_server.zig`) and is **not** linked into
  `libmahina` or `wasm32`. Only the ~150-line embedded `test_harness.mah`
  (~4 KiB) enters `libmahina`/wasm if Q4 chooses built-in `testing`.
- **Cost:** ~600–900 lines of Zig (`src/test_cli.zig` + `viz`/`dap` replay
  wiring) and ~200 lines of pure mahina (`src/test_harness.mah`). Zero runtime
  cost for non-test runs; ~1–3 ms per test file spawn overhead.

---

## Phasing

1. **Phase 1 — `src/regex/` pure Zig engine:** parser, compile limits, NFA
   compiler, PikeVM, leftmost-first + UTF-8 code-point tests, countable
   linear-step proofs.
2. **Phase 2 — `regex` VM + keyframe integration:** `ObjectType.regex`,
   `vm.regex_metatable`, off-heap LRU cache, `src/stdlib/regex.zig`,
   `schema/trace.json` `HeapRegex`, `keyframeser.zig`, inventory CSV, 8-mode +
   wasm tests.
3. **Phase 3 — lazy DFA + prefix prefilter:** bounded transient DFA cache and
   literal prefix skip, differential-tested against PikeVM.
4. **Phase 4 — `args` public interface:** upgrade `tools/lib/args.mah` to the
   §2.2 spec with full test coverage; publish as `std/args@1.0.0` once doc 92
   Phase 5 lands (or wire as built-in if Q3 chooses that).
5. **Phase 5 — `mahina test` core:** `src/test_harness.mah`, `src/test_cli.zig`
   discovery, child-process worker pool, filters, timeouts, diffs, tracebacks,
   JSON output; switch `just test-tools` to `mahina test tools/`.
6. **Phase 6 — failure recording + replay:** `mahina test --record`,
   `wasm_entry.zig` `system_groups` replay parameter, `mahina viz --replay`,
   and `mahina dap` `effectsFile` launch.

---

## Questions

Only genuine matters of taste or direction; every option is feasible within the
design above.

1. **Q1 — Regex module name and namespace.**
   - **Option A (`regex`):** top-level built-in module `regex` (`regex.compile`,
     `regex.find`, …). Reserves `regex` in `pkg_resolve.builtin_modules` (doc
     92 §3).
   - **Option B (`re`):** shorter top-level built-in module `re` (Python/Rust
     habit). Reserves `re` in `pkg_resolve.builtin_modules` — a shorter name
     that is also a more common local variable name.
   - **Option C (`string.regex`):** subtable on the existing `string` module
     (`string.regex.compile`, …). Reserves **no** new built-in module name; puts
     both Lua patterns and regexes under `string`.

2. **Q2 — Shorthand character classes (`\d`, `\w`, `\s`, `\b`) in regex.**
   - **Option A (ASCII by default):** `\d` = `[0-9]`, `\w` = `[A-Za-z0-9_]`,
     `\s` = `[ \t\n\r\f\v]`, matching `string.*` (doc 06 S-D) and RE2's default.
     Needs no extra UCD category tables and emits zero `unicode_version` effects
     for case-sensitive patterns. (`.` and `[α-ω]` still operate on full
     Unicode scalar values.)
   - **Option B (Unicode by default):** `\d`, `\w`, `\s`, `\b` cover Unicode
     categories from the vendored `vendor/ucd/16.0.0/UnicodeData.txt` (matching
     Rust `regex` and Python 3 `re`), adding ~15 KiB of generated range tables
     and pinning `unicode_version` whenever a shorthand class is used.

3. **Q3 — Where argument parsing lives.**
   - **Option A (`std/args` package):** pure-mahina package on gothab.io (kept
     at `tools/lib/args.mah` until doc 92 Phases 4–5 land). Claims no built-in
     module name and adds zero bytes to `libmahina`/wasm; requires a
     `mahina.toml` + `mahina install` to use outside this repo.
   - **Option B (built-in module `cli` or `args`):** embedded pure-mahina module
     available in manifest-free single-file scripts without install; claims a
     top-level name in `pkg_resolve.builtin_modules` and lives inside
     `libmahina`/wasm.
   - **Option C (repo-only):** keep `tools/lib/args.mah` internal to this
     repository and do not ship a standard argument parser.

4. **Q4 — How `testing` is exposed to test files.**
   - **Option A (built-in module `testing`):** embedded pure-mahina module in
     `libmahina`, listed in `pkg_resolve.builtin_modules`. Claims the name
     `testing` globally; in return, `mahina foo_test.mah`, `mahina test`,
     `mahina dap`, `mahina viz`, and the LSP all resolve `require("testing")`
     uniformly without special cases.
   - **Option B (runner-preloaded `testing`):** injected via `package.preload`
     only by `mahina test` (and replay). Claims no name in `builtin_modules`;
     running `mahina foo_test.mah` directly does not work without `mahina test`,
     and `lsp`/`viz`/`dap` need test-mode preload handling.

5. **Q5 — Recording policy for `mahina test`.**
   - **Option A (opt-in `--record`):** off by default (zero recording overhead,
     and tests using unrecordable `proc.spawn` run without surprises);
     `mahina test --record` records every file and saves recordings only on
     failure.
   - **Option B (on by default, skip unrecordable):** `mahina test` records by
     default so even an unexpected first-time flaky failure leaves a replayable
     recording; tests that hit `proc.spawn`/`inherit` automatically re-run
     unrecorded with a note, and `--no-record` opts out.

---

## References

- `TODO.md` — "What the Python tools needed that mahina lacks"
- `docs/design/00-architecture.md` — architecture and determinism principles
- `docs/design/04-snapshot-replay-schema.md` — keyframe and effect-log formats
- `docs/design/06-strings-and-bytes.md` — UTF-8 code-point strings, `unicode_version` pin, Lua pattern scope
- `docs/design/75-process-spawn-and-shell.md` — `proc.run`/`proc.spawn` recording rules (Q1, §5)
- `docs/design/83-formatter.md` & `src/fmt_cli.zig` — CLI walk/skip/exit-code conventions
- `docs/design/86-debugger.md` & `src/dap/adapter.zig` — time-travel debugger and DAP launch
- `docs/design/92-packages.md` & `src/pkg_resolve.zig` — `std/*` packages and `builtin_modules` reservation rule
- `tools/lib/args.mah`, `tools/lib/test.mah`, `tools/lib/corpus.mah`, `tools/jit_board.mah`, `tools/glue-census.mah`
