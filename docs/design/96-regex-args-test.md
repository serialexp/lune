# 96 — Regular expressions, argument parsing, and `mahina test` — Design

Status: approved, not yet implemented
Owner: swift-turtle (taken over from sunny-salmon)
Last updated: 2026-12-28

## Implementation status

Tracking the gap between this design and what is on main. Tick items as they
land; move whole phases to Done once everything inside them is checked.

Landing order: **Phase 1 → Phase 2 → Phase 3 → Phase 5 → Phase 4 → Phase 6**.
Object type ordinals, keyframe wire tags, and format version bumps in this doc
are **provisional**: docs 93, 94, 95, and 96 land in that order, one at a time,
and whichever lands later renumbers to the next free ordinal/version.

### Done

- [x] **Q1–Q5 — taste and placement decisions** (§Decisions):
  - **Q1 → Option A (`regex`):** top-level built-in Zig module `regex`.
  - **Q2 → Option A (ASCII shorthands):** `\d`, `\w`, `\s`, `\b` are ASCII by
    default.
  - **Q3 → Option A (`std/args`):** pure-mahina package kept in
    `tools/lib/args.mah` until doc 92's package registry works.
  - **Q4 → Option A (built-in `testing`):** embedded pure-mahina module
    `testing`.
  - **Q5 → Option A (opt-in `--record`):** failure recording is enabled by
    `mahina test --record`.

### Outstanding

- [ ] **Phase 1 — linear-time regex core (`src/regex/`)**: parser, syntax
  validation and compile limits, vendored Unicode 16.0.0 `CaseFolding.txt`
  (`C + S`) table generation in `src/gen/unicode_case.zig`, NFA bytecode
  compiler, PikeVM matcher with `PollHook` interrupt checks, leftmost-first and
  UTF-8 code-point conformance suite, single-search `O(N * M)` step-bound tests
  on pathological inputs, and quadratic global-iteration (`a.*b|a`) step-count
  test (§1.3–§1.7).
- [ ] **Phase 2 — `regex` VM, GC pacing, keyframes, and LSP**: provisional
  `ObjectType.regex`, shared `vm.regex_metatable`, `Vm.pollInterrupt` +
  `DebugHooks.native_poll` / `Session.nativePoll` (Ctrl-C, timeouts, debugger
  pause/terminate inside long matches), off-heap `CompiledProgram` on `vm.gpa`
  with cache-invisible GC byte-debt charging (`Heap.string_debt` / doc 94
  `byte_debt`), lean `Match` table (`group_count`, `starts`, `finishes`,
  conditional `named`), `src/stdlib/regex.zig`, `pkg_resolve.builtin_modules`,
  `src/lsp/` built-in & `require("<builtin>")` support, `schema/trace.json`
  `HeapRegex` + `regex_metatable_id`, `keyframeser.zig`
  capture/restore/recompile, `docs/lua-stdlib-inventory.csv` +
  `docs/differences-from-lua.md`, 8-mode determinism, wasm tests, and
  ReleaseFast `matches` throughput/allocation measurement (§1.6, §1.9).
- [ ] **Phase 3 — lazy DFA and literal prefix fast path**: UTF-8 byte-level
  forward lazy DFA preserving leftmost-first priority order, anchored reverse
  lazy DFA for `match_start`, full-subject `[match_start, match_end]` bounds
  passed to PikeVM (never a subslice), bounded 256 KiB transient cache with
  PikeVM fallback, fixed-prefix prefilter, boundary-context tests (`\b`, `^`,
  `$`, `\A`, `\z` just outside the window), differential fuzz against PikeVM,
  and ReleaseFast `matches` re-measurement (§1.2, §1.3).
- [ ] **Phase 5 — `mahina test` CLI and harness** *(lands 4th, before Phase 4)*:
  embedded pure-mahina `testing` harness (`test`, `skip`, `ok`, `eq`, `ne`,
  `near`, `err`, `fail`, cycle-safe deep diff, immediate execution at `t.test`,
  `async function` driving via `await`, `xpcall` + live assertion traceback,
  host-side `@testing_emit` / `@testing_config` sink for replay equivalence),
  `src/lsp/` knowledge of `testing`, `src/test_cli.zig` discovery, child
  worker pool (POSIX process groups + Windows Job Objects / cancel events),
  interrupt-before-kill `--timeout`, `--filter`, `--jobs`, `--fail-fast`,
  `--verbose`, `--list`, `--format json`, CLI non-zero exit on standalone
  failure, and migrating `just test-tools` (4 fast tool tests) and `just fuzz`
  (`tools/test_fuzz_jit.mah`) (§3.1–§3.6).
- [ ] **Phase 4 — `std/args` public interface** *(lands 5th, after Phase 5)*:
  evolve `tools/lib/args.mah` to the general-purpose `args` specification
  (subcommands, negatable/count flags, choices, custom converters, short-option
  bundling, structured `parse_argv` result without `_help` collision, spec
  validation, dynamic help wrapping) and migrate existing tools; publish as
  `std/args@1.0.0` once doc 92 Phase 5 lands (§2).
- [ ] **Phase 6 — failure recordings and replay**: `mahina test --record`
  saving `.mahinaeff` + complete `run.json` (filters, engine flags, groups,
  package map, source SHA-256 hashes) on failure and on `--timeout` (via VM
  interrupt before kill), replay source-hash verification refusing changed
  files, `wasm_entry.zig` accepting recorded `system_groups` / `test_config` /
  `PackageMap` in `mahina_replay`, `mahina viz --replay <dir|eff>` opening
  directly on the failing safepoint, and `mahina dap` `effectsFile` replay
  launch (§3.7).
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

- **Linear-time regex search:** every single search (`is_match`, `find`,
  `match`) runs in `O(N * M)` time (and global iteration across all matches in
  `O(N^2 * M)` worst case, matching RE2 and Rust `regex`), with bounded compile
  and match memory, interruptible match loops, full UTF-8 code-point indexing
  (doc 06), and byte-identical determinism across CLI, embedding, and wasm.
- **Idiomatic argument parsing:** a general-purpose, pure-mahina parser with
  subcommands, clean pure/CLI separation, and zero VM bloat.
- **First-class `mahina test`:** zero-config discovery, OS-level file
  isolation, parallel execution, immediate test execution with `async` support,
  pinpoint failure locations with diffs, and opt-in deterministic recordings of
  failing or timed-out tests that replay in `mahina viz` and `mahina dap`.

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

**Decision (Q1 = A): built-in Zig module `regex`.**

Adding a top-level built-in name reserves `"regex"` in
`pkg_resolve.builtin_modules` (`src/pkg_resolve.zig`), which means no project
may use `regex` as a `[dependencies]` short name and a local `regex.mah`
requires explicit `require("regex.mah")` (doc 92 §3, §5.2 rule 1–2). This is
the same trade-off already accepted for `json`, `proc`, and `aio`.

### 1.2 Why Zig, not mahina (speed analysis)

Micro-measurements on a **ReleaseFast** `mahina` binary (x86-64 Linux,
`--time` execute-only wall time, 3-run median) compare Zig `string.find`
against pure-mahina scanning loops before any full regex machinery is added:

| Workload | tier-0 | `--jit-native` |
|---|---|---|
| 105 KB ASCII: `string.find` (`%d+`, 5,000 matches) | 0.65 ms (~160 MB/s) | 0.80 ms (~131 MB/s) |
| 105 KB ASCII: trivial 3-state loop (`string.codepoint`) | 2.50 ms (~42 MB/s) | 1.16 ms (~90 MB/s) |
| 1.05 MB ASCII: `string.find` (`%d+`, 50,000 matches) | 6.76 ms (~155 MB/s) | 6.36 ms (~165 MB/s) |
| 1.05 MB ASCII: trivial 3-state loop (`string.codepoint`) | 25.1 ms (~42 MB/s) | 7.13 ms (~147 MB/s) |
| 1.05 MB UTF-8: trivial 3-state loop (`s:codes()`) | 36.8 ms (~29 MB/s) | 11.6 ms (~90 MB/s) |
| 1.05 MB ASCII: minimal 2-thread NFA sparse-set loop | 84.0 ms (~12.5 MB/s) | 90.4 ms (~11.6 MB/s) |

A trivial ASCII loop is only ~3.7× slower than `string.find` in tier-0 and
approaches it under `--jit-native`, **but** the moment the loop resembles an
actual NFA simulator the gap opens wide:

- **State-machine inner loop:** even a stripped-down 2-thread sparse-set loop
  (no epsilon closures, no capture-slot arrays, no character-class binary
  search, no UTF-8 decoding) drops to **12.5 MB/s** in tier-0 (13× slower than
  `string.find`) and gets **slower** under `--jit-native` (90.4 ms vs 84.0 ms)
  because polymorphic bytecode dispatch and per-step table mutations defeat
  tracing. Adding real PikeVM machinery (epsilon closures, capture copies,
  range tables) pushes a pure-mahina engine down to single-digit MB/s, and CLI
  tools, tests, `wasm`, `mahina dap`, and replay all run on tier-0 without
  native JIT.
- **UTF-8 access:** mahina strings are code-point-indexed (`string.codepoint`
  scans from the start on non-ASCII strings unless iterated with `s:codes()`,
  and `s:encode()` allocates a full `N`-byte buffer before matching begins). A
  Zig engine reads the interned `String.bytes()` slice directly with zero
  copying.
- **Real workloads:** tools such as `tools/jit_board.mah` scan tens of
  megabytes of disassembly and counter output. In a pure-mahina PikeVM at a few
  MB/s, a 20 MiB scan takes several seconds; in Zig with a lazy DFA fast path
  over `[]const u8`, it takes tens of milliseconds.

### 1.3 Engine architecture, complexity, interrupts, and limits

The engine lives in a pure, host-free Zig package `src/regex/` (mirroring
`src/stdlib/pattern.zig`: no `Vm`, no `std.Io`, wasm32-freestanding clean) and
uses the standard RE2 / Rust `regex` two-tier design:

1. **Literal prefix prefilter** (when the compiled NFA begins with a fixed
   non-empty byte prefix): jump straight to candidate positions with
   `std.mem.indexOf`.
2. **Bounded lazy DFA** (Phase 3): determinizes NFA state sets on demand over
   UTF-8 byte transitions into a fixed-cap transient cache (default **256 KiB**
   per compiled program, shared across its forward and reverse tables).
   - **UTF-8 and boundary context:** the NFA compiles Unicode scalar-value
     matches and character classes down to UTF-8 byte-sequence transitions
     (standard Cox / RE2 / Rust `regex-automata` UTF-8 range compiler), so the
     DFA advances one byte per step (optionally compressed via byte equivalence
     classes). Zero-width assertions (`^`, `$`, `\A`, `\z`, `\b`, `\B`) are
     encoded in the DFA state key as look-behind context bits (previous byte
     was start-of-subject / `\n` / ASCII word `[A-Za-z0-9_]`), initialized from
     the true byte `subject[search_start - 1]` when `search_start > 0` (never
     treating `search_start` as start-of-subject) and checked against
     `subject[pos]` at end-of-search.
   - **Leftmost-first priority in forward DFA states:** each lazy DFA state
     stores an **ordered** sequence of NFA instruction PCs preserving PikeVM
     thread-priority order from epsilon closure, with **quit-after-match
     truncation** (RE2 / Rust `regex-automata` `MatchKind::LeftmostFirst`):
     whenever epsilon closure reaches a `Match` instruction, all lower-priority
     NFA states after that `Match` are dropped (they can never beat the already
     matched higher-priority thread), while higher-priority states *before*
     that `Match` stay alive. For unanchored search, the unanchored `(?s:.)*?`
     prefix loop is injected at lowest priority only while no match has been
     seen; once any match state is visited, the unanchored prefix is pruned so
     later start positions cannot shadow the leftmost start. Running forward
     until a dead state (or end of input) yields the exact leftmost-first
     `match_end`.
   - **Finding `match_start` via anchored reverse DFA:** once the forward DFA
     finds `match_end` (starting from `search_start`), a lazily compiled
     **reverse NFA** (reversed edges and concatenation order, `\A`↔`\z`,
     `^`↔`$`, symmetric `\b`/`\B`) drives an anchored **reverse lazy DFA**
     starting at `match_end` (with look-ahead context from `subject[match_end]`
     if `match_end < subject.len`) and scanning backwards down to
     `search_start`, keeping the **smallest** (furthest-back) matching start
     position `match_start`. Because the forward DFA pruned all starts strictly
     after the winning start, the smallest matching `start >= search_start`
     that reaches `match_end` is the exact leftmost-first `match_start`.
   - **Full subject + bounds to PikeVM (never a subslice):** for `is_match`,
     the forward DFA alone suffices. For `find`/`match`/`matches`/`replace`
     with no capturing groups, `(match_start, match_end)` from forward+reverse
     DFA is already complete. When capturing groups are requested, the DFA
     hands `(subject, match_start, match_end, anchored = true)` — **always the
     full `subject` slice plus byte bounds, NEVER `subject[match_start..match_end]`**
     — to the PikeVM. Passing the full subject ensures `\b`, `\B`, `^`, `$`,
     `\A`, and `\z` inspect the true bytes outside `[match_start, match_end]`
     (`subject[match_start - 1]` and `subject[match_end]`) while PikeVM work
     stays bounded by `(match_end - match_start) * M`.
   - **Cache budget and fallback:** if the 256 KiB lazy DFA cache fills, it
     flushes once; if it fills again within the same search, that search falls
     back directly to the PikeVM over `(subject, search_start, subject.len,
     anchored = false)`. The DFA cache is purely transient, excluded from
     keyframes and GC pacing charges, and never observable.
3. **Thompson NFA / PikeVM** (Phase 1, always the semantic oracle): simulates
   all active NFA threads in lockstep, one Unicode scalar value per step, using
   generation-stamped sparse sets for `O(1)` per-instruction deduplication.
   Always receives the full `subject` slice plus `(start_byte, end_byte,
   anchored)` bounds so anchors read true subject context across window edges.

**Worst-case complexity (stated plainly, matching RE2 and Rust `regex`):**

- **Single search (`is_match`, `find`, `match`):** guaranteed **`O(N * M)`**
  worst-case time where `N` is the input byte length and `M` is the compiled
  NFA instruction count. No backtracking engine exists anywhere in the stack.
- **Global iteration (`matches`, `replace`, `split`):** **`O(N^2 * M)`** worst
  case. Finding all matches repeatedly calls single-match search from the end
  of the previous match. A pattern that must scan to the end of the subject
  before settling on a short fallback match — such as `a.*b|a` on `"aaaa..."`
  (with no `'b'`) — scans the remaining `N - k` bytes to discover there is no
  `'b'`, returns the 1-byte `"a"` match, and advances by 1 byte, costing
  `O(N * M)` per match and `O(N^2 * M)` total. Both this design and user-facing
  docs (`docs/differences-from-lua.md`, `docs/lua-stdlib-inventory.csv`) state
  this bound explicitly; the Phase 1 test suite includes a countable step-count
  test on `a.*b|a` against `"a"^N` verifying both `<= N * M` per search and
  quadratic total steps across `matches`.

**Interruptibility (time limits, Ctrl-C, and debugger pause/terminate):**

With `M <= 16,384` and a 100 MB subject, a single `O(N * M)` search can run for
minutes inside one native call. Both the PikeVM loop and the lazy DFA scan loop
(as well as the outer `matches`/`replace`/`split` loops) take an optional
host-free `PollHook`:

```zig
pub const PollError = error{ Interrupted, DebugTerminated };
pub const PollHook = struct {
    ctx: *anyopaque,
    check: *const fn (ctx: *anyopaque) PollError!void,
};
```

The matcher decrements a local step counter and invokes `hook.check(hook.ctx)`
every **4,096 NFA steps** (PikeVM) or **4,096 input bytes** (DFA) — one
predicted branch per 4,096 steps, negligible overhead.

In the VM (`src/interp.zig`), a general reusable helper
`Vm.pollInterrupt(self: *Vm) Error!void` (available to any long-running native,
Rule Z-6) wires `PollHook` to all three existing stop mechanisms:

1. **Ctrl-C / timeout / embedder interrupt:** checks
   `self.heap.interruptPending()` (`*const volatile bool`, async-signal-safe,
   `src/gc.zig:1298`). Returns `Error.Interrupted`, which `narrowError` maps
   to `Error.Interrupted` (`src/interp.zig:16883`) and `pcall`/`xpcall` cannot
   catch (`interp.catchable == false`).
2. **Debugger terminate:** if `self.debug` is attached and
   `d.flags.load(.acquire) & DebugHooks.flag_terminate != 0`, returns
   `Error.DebugTerminated` (also non-catchable).
3. **Debugger pause / pending requests:** if `self.debug` is attached and
   `d.flags.load(.acquire) & (DebugHooks.flag_pause | DebugHooks.flag_requests) != 0`,
   calls a new `DebugHooks.native_poll: ?*const fn (ctx: *anyopaque, vm: *Vm) Error!void`
   callback implemented by `Session.nativePoll` (`src/debug/session.zig`).
   `Session.nativePoll` drains pending transport requests, checks terminate,
   and on `Flags.pause` clears `Flags.pause` and calls `self.stop(.{ .reason =
   .pause }, ...)` **in place** at the calling frame's call site (`frame.pc -|
   1`), without taking a keyframe (a mid-native point is not a capturable
   prologue), without advancing stepping/breakpoints, and without touching the
   VM heap or `safepoint_seq`. Continuing resumes the regex match right where
   it paused; terminating unwinds immediately with `Error.DebugTerminated`.

On an uninterrupted run, `pollInterrupt` allocates nothing, emits zero effects,
and changes no VM state (8-mode identical).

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
| Lazy DFA cache size | 256 KiB per program (transient; falls back to PikeVM) | Match |
| Interrupt poll interval | 4,096 NFA steps / 4,096 DFA bytes | Match |

The `src/regex/` test suite asserts countable step bounds (`nfa_steps <= N * M`
for single searches — Rule #22, no wall-clock assertions) on classic
catastrophic-backtracking patterns such as `(a+)+b`, `(a|aa)+b`, and
`a?^30 a^30`, plus the quadratic total-step test on `a.*b|a` under `matches`.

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
| `\d`, `\D`, `\w`, `\W`, `\s`, `\S` | ASCII shorthands (Q2 = A): `\d` = `[0-9]`, `\w` = `[A-Za-z0-9_]`, `\s` = `[ \t\n\r\f\v]`, and their complements over Unicode scalar values |
| `^`, `$` | Start/end of subject (or start/end of line under `m`, matching `\n`) |
| `\A`, `\z` | Always start/end of subject, ignoring `m` |
| `\b`, `\B` | Word boundary / non-word boundary using ASCII `\w` (`[A-Za-z0-9_]`) |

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

- **Indices:** `init`, `m.start`, `m.finish`, `m.starts[i]`, and
  `m.finishes[i]` are 1-based code-point indices, inclusive `[start, finish]`,
  with an empty match at position `p` reporting `start = p, finish = p - 1`
  (identical to `string.find`), so `s:sub(m.start, m.finish)` always equals
  `m.text` and never splits a UTF-8 sequence.
- **Fast index conversion:** `String.header.flags.str_ascii` (doc 28 §2) lets
  ASCII strings use byte offsets directly in `O(1)`. For non-ASCII strings,
  `init` is converted char→byte once, and `matches`/`replace`/`split` maintain
  a monotonic `(byte_pos, cp_pos)` cursor as matches advance so **index
  conversion itself** stays `O(N)` total (never adding an `O(N^2)` UTF-8 rescan
  on top of regex matching, whose own global-iteration worst case remains
  `O(N^2 * M)` per §1.3).
- **Matching unit:** `.` and `[...]` match whole Unicode scalar values (unlike
  Lua patterns' ASCII bracket-set caveat in doc 06 S-D). Shorthand classes
  `\d`, `\w`, `\s`, `\b` are ASCII (Q2 = A), so case-sensitive patterns emit
  **zero** `unicode_version` effects.
- **Exact definition of `i` / `(?i)` — Unicode Simple Case Folding
  (`CaseFolding.txt` statuses `C + S`):**
  - Uses **Simple Case Folding** from Unicode 16.0.0 `CaseFolding.txt`
    (entries with status `C` = common and `S` = simple, excluding multi-char
    `F` and Turkic `T`), **not** `UnicodeData.txt` `Simple_Uppercase_Mapping` /
    `Simple_Lowercase_Mapping`. This matches RE2, Rust `regex`, Go `regexp`,
    and UTS #18 RL1.5.
  - Two scalar values `a` and `b` match under `(?i)` iff
    `simpleCaseFold(a) == simpleCaseFold(b)` (a true symmetric, transitive
    1:1 equivalence relation). Explicitly:
    - `'s'` (`U+0073`), `'S'` (`U+0053`), and `'ſ'` (LATIN SMALL LETTER LONG S,
      `U+017F`) are equivalent (all fold to `'s'`);
    - `'k'` (`U+006B`), `'K'` (`U+004B`), and `'K'` (KELVIN SIGN, `U+212A`)
      are equivalent (all fold to `'k'`);
    - `'σ'` (`U+03C3`), `'Σ'` (`U+03A3`), and `'ς'` (FINAL SIGMA, `U+03C2`)
      are equivalent;
    - `'ß'` (`U+00DF`) and `'ẞ'` (`U+1E9E`) are equivalent (status `S`;
      multi-char `ß` → `"ss"` is status `F` and is **not** used, preserving
      1:1 scalar-value matching);
    - Unlike `toLower(a) == toLower(b)` from `UnicodeData.txt` (where
      `toLower('ſ') == 'ſ' != 's'` and `toUpper('K') == 'K' != 'K'`), `C + S`
      folding makes every equivalence class exact in both directions.
  - Character classes `[...]` compiled with `(?i)` close every range `[lo..hi]`
    under `C + S` equivalence; negated classes `[^...]` close the positive set
    under `C + S` **first** and then complement over Unicode scalar values (so
    `(?i)[^s]` excludes `'s'`, `'S'`, and `'ſ'`).
  - **Vendoring and effect pinning:** `CaseFolding.txt` from Unicode 16.0.0 is
    vendored alongside `vendor/ucd/16.0.0/UnicodeData.txt` (SHA-256 recorded in
    `vendor/ucd/16.0.0/README.md`, fully offline), and
    `tools/gen_unicode_case.mah` emits the sorted `C + S` fold and
    equivalence-class tables into `src/gen/unicode_case.zig`. Whenever a
    pattern compiles or matches with `i` active (pinned unconditionally when
    `i` is enabled, regardless of whether non-ASCII characters appear in the
    subject), the VM calls `interp.noteUnicodeVersion(vm)`, pinning the
    `unicode_version` session effect (16.0.0) so replay stays byte-identical
    across future Unicode upgrades. Patterns without `i` emit **zero** effects.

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
re:group_count()                 --> integer (number of capturing groups C, excluding group 0)
re:group_names()                 --> { string, ... } (in group-index order)
tostring(re)                     --> "regex(...)" (deterministic; no pointer)
```

**`Match` table shape** (plain mahina table, lean allocation layout):

```lua
-- Pattern with capturing groups (including named groups):
{
    start       = 5,              -- 1-based code-point start of full match
    finish      = 12,             -- 1-based code-point inclusive end (start - 1 if empty)
    text        = "args=\"1 2\"", -- matched substring
    group_count = 3,              -- exact capturing group count C (use 1..m.group_count, never #m.groups)
    groups      = { "args", "1 2", nil }, -- 1..C captured strings (nil if unmatched)
    starts      = { 5, 11, nil },         -- 1..C flat integer array of 1-based starts (nil if unmatched)
    finishes    = { 8, 13, nil },         -- 1..C flat integer array of 1-based inclusive ends (nil if unmatched)
    named       = { key = "args", val = "1 2" }, -- ONLY allocated when pattern declares named groups (nil otherwise)
}

-- Pattern with zero capturing groups (group_count == 0):
{
    start       = 5,
    finish      = 9,
    text        = "12345",
    group_count = 0,
    -- groups, starts, finishes, named are all nil (1 table allocation per match instead of 5+)
}
```

Why this shape:

- Replacing nested `spans = { {s, e}, ... }` with two flat integer arrays
  (`m.starts`, `m.finishes`, packed in `ArrayPart.Lane.i64`) eliminates `C`
  sub-table allocations per match.
- Creating `m.named` only when the pattern declares at least one `(?<name>...)`
  group, and omitting `m.groups`/`m.starts`/`m.finishes` when
  `group_count == 0`, drops 0-group matches from 5+ tables to **1 table per
  match** and unnamed multi-group matches to **4 tables per match**.
- Unmatched optional groups store `nil` in `groups`/`starts`/`finishes`, which
  makes Lua's `#m.groups` unreliable; `m.group_count` (and `re:group_count()`)
  always gives the exact group count `C` for `for i = 1, m.group_count do`.
- Separating `groups`, `starts`, `finishes`, and `named` from
  `start`/`finish`/`text`/`group_count` means a named capture called
  `(?<start>\d+)` or `(?<text>.*)` can never collide with metadata fields.
- Phases 2 and 3 measure `re:matches` on a large input with many small matches
  (e.g. 1 MiB / 50,000+ matches, both 0-group and multi-group patterns,
  ReleaseFast `--time` and `--mem-stats`) to verify allocation and throughput
  budgets (Rule #20).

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

#### Holding, GC pacing, caching, and keyframes

- **GC object (`ObjectType.regex`, ordinal provisional):** a compiled regex is
  a dedicated immutable GC heap object (`src/regex_obj.zig`, embedded
  `GcHeader`, `type(re) == "userdata"`, matching `file` and `host` in
  `src/value.zig:241`). It holds:
  - `pattern: *String` (interned; traced by `gc.blacken`),
  - `flags: Flags` (packed `u8`),
  - `charged: usize` (GC pacing units charged on creation, refunded in
    `destroyObject`),
  - `program: *CompiledProgram` (ref-counted, off-heap Zig struct holding NFA
    bytecode, char-class range tables, capture-name table, literal prefix, and
    optional transient `*LazyDfa`; freed when its last owner drops on GC sweep or
    cache eviction).
  A shared `vm.regex_metatable` (with `__index = vm.regex_methods`,
  `__tostring`, `__metatable = "regex"`) is installed on VM init, mirroring
  `vm.file_metatable` (`src/keyframeser.zig:657,1823`).
- **Accounted allocator and cache-invisible GC pacing (Rule Z-4, matching doc
  94):**
  - Every `CompiledProgram` and its transient `LazyDfa` cache are allocated
    through the VM's injected allocator (`vm.gpa` / `vm.heap.gpa`), so
    `TrackingAllocator` (`--mem-stats`) and `std.testing.allocator` account for
    and leak-check every byte.
  - Each `CompiledProgram` computes a deterministic `program_bytes: usize`
    covering its immutable compiled representation (NFA instructions, range
    tables, group names, literal prefix) and **explicitly excluding** the
    transient `LazyDfa` cache (which grows lazily during matching and must
    never perturb GC timing).
  - Creating a `Regex` GC object (`regex.compile` or keyframe restore) charges
    `charged = gc.stringUnits(program.program_bytes)` (`program_bytes / 256`,
    the exact mechanism doc 94 uses for `bytes` and `gc.zig` already uses for
    `String`/`ByteBuf`) to `heap.string_debt` (renamed `heap.byte_debt` when
    doc 94 lands) and calls `heap.retarget()`. Sweeping the `Regex` in
    `destroyObject` refunds `r.charged` symmetrically.
  - **Cache invisibility invariant:** the GC pacing charge on a `Regex` object
    is **identical whether `program` was freshly compiled or retrieved from the
    one-shot LRU cache**. Otherwise a cache hit would charge 0 while a miss
    charged `program_bytes / 256`, making cache state observable through GC
    collection timing and breaking determinism across cache warmths.
- **One-shot cache (unobservable to GC and keyframes):** `Vm` owns a fixed-size
  off-heap LRU cache (64 entries, 256 KiB compiled-program cap, 2 MiB total
  transient DFA cap across cached entries) mapping `(pattern_bytes, flags)` to
  ref-counted `*CompiledProgram`, all allocated on `vm.gpa`. Because cache
  entries are **not** GC objects, hits, misses, and evictions never touch
  `GcHeader.id`, `next_obj_id`, `next_display_number`, GC pacing debt, or
  snapshot bytes. `regex.compile` always allocates a fresh GC `Regex` shell
  (deterministic `GcHeader.id` and deterministic `charged` debt), sharing the
  underlying immutable `*CompiledProgram` when present in cache.
- **Keyframes (`schema/trace.json`, wire tag and version provisional):** bumps
  `SnapshotFile` version; `HeapRegex` serializes **only** `{ pattern_id: u32,
  flags: u8 }` (5 bytes), and `Keyframe` adds `regex_metatable_id: u32` (exact
  mirror of `file_metatable_id`). Neither the compiled NFA bytecode nor the
  lazy DFA cache nor the VM's one-shot LRU cache is serialized. On restore,
  `keyframeser` resolves `pattern_id` to the restored interned `*String`,
  recompiles `(pattern, flags)` deterministically (rejecting invalid
  patterns/flags on malformed snapshots), and restores the exact same
  `charged = stringUnits(program.program_bytes)` GC debt. Changing internal NFA
  instruction layout in future mahina releases never invalidates old keyframes.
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
| Complexity | Backtracking (bounded by `max_depth = 200`) | `O(N * M)` per search; `O(N^2 * M)` worst case across `matches`/`replace`/`split` (same as RE2 and Rust `regex`) |
| JIT status | Recorded natively (`sfindp`/`smatch`/`sgmatch`) | Ordinary native calls |
| Best for | Quick literal/simple scans, hot JIT loops | Parsing, alternation, named captures, untrusted patterns |

Neither engine borrows syntax from the other: `string.*` stays unchanged, and
`regex.*` rejects Lua `%` classes. Documentation (`docs/differences-from-lua.md`,
`docs/lua-stdlib-inventory.csv`) states both the boundary and the exact
complexity (`O(N * M)` per search, `O(N^2 * M)` worst case for global
`matches`/`replace`/`split` on patterns like `a.*b|a` that scan to the end
before falling back to a short match).

### 1.9 Determinism, LSP, embedding, wasm, and cost

- **Determinism and replay:** pure function of `(pattern, flags, subject,
  init)`. Zero host effects for case-sensitive patterns (ASCII shorthands per
  Q2 = A); `(?i)` pins the existing `unicode_version` effect (Unicode 16.0.0,
  `CaseFolding.txt` `C + S`) via `interp.noteUnicodeVersion(vm)`. Keyframes
  carry only `(pattern_id, flags)` and recompile identically with identical GC
  debt.
- **Language server (`src/lsp/`):** `"regex"` is added to
  `pkg_resolve.builtin_modules` (picked up automatically by `src/lsp/modules.zig`),
  `regex.*` and `regex:*` rows with signatures are added to
  `docs/lua-stdlib-inventory.csv` (picked up at comptime by
  `src/lsp/stdlib_db.zig` for hover, `regex.` completion, and signature help),
  `interp.builtin_global_names` picks up `"regex"` via `base_natives`, and
  `src/lsp/server.zig` `moduleAccess` is extended to resolve `.builtin`
  `require` locals (`local re = require("regex"); re.find(...)`) against
  `stdlib_db` (helping all built-ins, Rule Z-6).
- **Embedding and wasm:** `regex` belongs to the **core** tier (no
  `system_groups` gate; always available in CLI, C/Rust embedding, and
  `wasm32-freestanding`). No new C/Rust FFI functions are required beyond
  standard VM values.
- **Cost:** ~1,800–2,500 lines of pure Zig (`src/regex/` + `src/stdlib/regex.zig`),
  ~25–45 KiB stripped binary / wasm size (plus ~6 KiB for `CaseFolding.txt`
  `C + S` fold tables in `src/gen/unicode_case.zig`). Zero runtime cost for
  programs that never call `regex`.

---

## 2. Argument parsing

### 2.1 Placement: `std/args` package (Q3 = A)

**Decision (Q3 = A): `std/args` pure-mahina package, kept in
`tools/lib/args.mah` until doc 92's package registry works.**

- Argument parsing is ~400–500 lines of pure mahina, runs once at CLI startup
  over a few dozen tokens (microseconds), and needs no Zig speed or host seams.
- Fits doc 92 §9 ("packages are pure mahina") and dogfoods `mahina add args` →
  `std/args`.
- Claims **zero** names in `pkg_resolve.builtin_modules` (`args` is a very
  common local module and variable name) and adds **zero** bytes to
  `libmahina`, wasm, or the snapshot schema.
- *Staging:* until doc 92 Phases 4–5 (download/install/publish) land, the
  source evolves in place at `tools/lib/args.mah` to the public v1.0 interface
  below so it can be published directly as `std/args@1.0.0` once the registry
  is live.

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
  `std/args`.

---

## 3. A test runner (`mahina test`)

### 3.1 Split between CLI (Zig) and mahina code

The boundary follows the same pure-core / CLI-shell split as `mahina fmt` (doc
83):

| Responsibility | Home | Why |
|---|---|---|
| CLI flags (`--filter`, `--jobs`, `--timeout`, `--record`, `--format`, …) | Zig CLI (`src/test_cli.zig` via `main.zig`) | Subcommand dispatch (`mahina test`), process exit codes, OS signals |
| Test file discovery (sorted directory walk, skip list, symlink handling) | Zig CLI (`src/test_cli.zig`) | Reuses `fmt_cli.zig`'s exact filesystem walk conventions |
| Worker pool, OS process isolation, per-file timeouts, event pipe, output serialization | Zig CLI (`src/test_cli.zig`) | Spawns `mahina test --worker ...` child processes with process-group / Job Object kill and graceful interrupt-before-kill |
| Recording management (`.mahinaeff` + `run.json`), `viz --replay` / `dap` replay | Zig CLI / `viz_server.zig` / `dap/adapter.zig` | Owns effect serialization, source-hash verification, and replay entry points |
| Immediate test execution (`test`, `skip`), `async` driving via `await`, assertions (`ok`, `eq`, `ne`, `near`, `err`, `fail`), cycle-safe deep diff, `xpcall` + traceback filtering | Pure mahina (`src/test_harness.mah`, embedded via `@embedFile`) | Idiomatic mahina value inspection, table diffing, zero C/Zig glue for user assertions |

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
- **Audit of every file `mahina test tools/` discovers in this repository:**
  Running `mahina test tools/` matches five files:
  - `tools/test_hashgate.mah` — fast unit/negative-gate tests (`just test-tools`).
  - `tools/test_bench_tools.mah` — fast unit tests for bench/board tools (`just test-tools`).
  - `tools/test_phase3_tools.mah` — fast unit tests for `junit-merge`/`gen_unicode_case`/embed (`just test-tools`).
  - `tools/test_jit_boundaries.mah` — fast unit tests for the JIT boundary scanner (`just check-jit-boundaries`).
  - `tools/test_fuzz_jit.mah` — **belongs to `just fuzz`, NOT `just test`**:
    it spawns 715+ child `mahina` / `--jit-native` processes (`25 × 11` tier-0
    and `40 × 11` `--jit-native` seeds) intended for a ReleaseFast build and
    far too heavy for `just test`'s Debug `zig-out/bin/mahina`.
  Therefore `just test-tools` invokes `mahina test` with explicit paths for the
  four fast unit-test files (not `mahina test tools/` blindly), while `just
  fuzz` runs `mahina test --timeout 300 tools/test_fuzz_jit.mah`. Running
  `mahina test tools/` manually still works on all five files (migrated to
  `testing`, with `tools/lib/test.mah` retired).
- **Project resolution (doc 92):** each worker loads the nearest `mahina.toml`
  / `mahina-packages.lock` via `src/pkg/project.zig`, exactly like
  `mahina <script>`, so tests can `require` the project's modules and
  dependencies without `package.path` hacks.

### 3.3 Authoring API, immediate execution, async support, and module visibility

**Decision (Q4 = A): built-in embedded pure-mahina module `testing`.**

- `testing` is listed in `pkg_resolve.builtin_modules` (`src/pkg_resolve.zig`),
  reserving the name globally so `require("testing")` resolves identically in
  `mahina test`, plain `mahina foo_test.mah`, `mahina viz`, `mahina dap`, and
  `mahina lsp`.
- To avoid paying Lua parse/compile cost or shifting heap object IDs in
  programs that never use `testing`, `testing` is installed lazily via an
  internal `@testing_loader` entry checked on `require("testing")` (Rule 2
  `.builtin` in `src/stdlib/package.zig`), compiling and caching
  `src/test_harness.mah` in `package.loaded["testing"]` on first `require`.
- `docs/lua-stdlib-inventory.csv` gains rows and signatures for `testing.test`,
  `testing.skip`, `testing.ok`, `testing.eq`, `testing.ne`, `testing.near`,
  `testing.err`, and `testing.fail`; `src/lsp/stdlib_db.zig` recognizes pure-
  mahina built-in module rows in its registration cross-check test, and
  `src/lsp/server.zig` resolves `local t = require("testing"); t.` against
  `stdlib_db`.

**Immediate execution (no deferred registration, no finalizer):**

Each `t.test(name, fn)` call runs `fn` **immediately, in source order** — it
does **not** queue cases for a deferred finalizer:

```lua
local t = require("testing")

local tmp = make_temp_dir() -- ordinary top-level setup

t.test("parses key=value pairs", function()
    t.eq(parse("a=1"), { a = "1" })
    t.ne(parse("a=1"), { a = "2" })
    t.ok(true)
    t.near(0.1 + 0.2, 0.3, 1e-9)
    t.err(function() parse("") end, "empty")
end)

t.test("reads fixture asynchronously", async function()
    local content = await aio.read(tmp .. "/fixture.txt")
    t.eq(content, "hello")
end)

t.skip("requires network", function()
    -- reported as skipped; body does not run
end)

remove_dir(tmp) -- ordinary top-level cleanup runs after the tests above
```

How immediate execution works across every mode:

- **Plain `mahina foo_test.mah`:** needs no trailing `t.run()` and no
  finalizer. Each `t.test` runs and reports immediately; top-level setup and
  cleanup are ordinary code. When `runSource` in `src/main.zig` finishes with
  `status == 0`, it checks the VM's host-side `vm.test_summary.failed` counter
  and exits `1` if any case failed (an explicit `os.exit(code)` still wins).
- **`--filter`:** checked directly inside `t.test(name, fn)` / `t.skip(name, fn)`
  against `<file>::<name>`. Non-matching cases return immediately without
  invoking `fn`.
- **`--list`:** checked directly inside `t.test` / `t.skip`: emits the matched
  case name without invoking `fn`. Because top-level code runs during `--list`,
  table-driven `for _, tc in ipairs(cases) do t.test(tc.name, ...) end` loops
  enumerate every generated case accurately. (Note: expensive setup belongs
  inside `t.test` or a lazy helper, since top-level statements execute during
  `--list` and even when all cases in a file are filtered out.)
- **`--fail-fast` (`-x`):** once any case in the file fails, subsequent
  `t.test` calls in the file return immediately without invoking their body,
  while top-level cleanup after the tests still runs normally.
- **No nested `t.test`:** calling `t.test` inside an already-running `t.test`
  body raises a clear error so the event stream stays flat and unambiguous.

**Async test bodies (`async function` / `await`):**

`aio` operations and doc 95's background process jobs are awaited, so a test
body may be an `async function()` (or any function returning a task). Inside
`t.test`:

```lua
local ok, err = xpcall(function()
    local r = fn()
    if type(r) == "table" then
        await r
    end
end, capture_traceback)
```

- **Zero overhead for synchronous tests:** a synchronous `fn()` returns `nil`,
  so `await` never executes and `vm.task_lib` is never lazily compiled. If a
  synchronous `fn()` happens to return a plain non-task table, `task.wait(r)`
  checks `rawget(r, TAG) == nil` and returns it immediately (`src/stdlib/task.lua:130`).
- **Async driving:** when `fn` is an `async function()`, `fn()` spawns its task
  coroutine and runs up to its first `await`, returning the task table `r`.
  `await r` on the main stack drives `task.wait(r)` (`runReady()` +
  `host_wait()`, servicing `aio.sleep`, `aio.read`, `aio.write`, and doc 95
  `proc.spawn` jobs) synchronously inside `t.test` until `r` settles — with no
  yield across `xpcall` — and re-raises `r.err` if the task failed.
- **`t.err(fn [, substr_or_re [, msg]])`:** likewise runs
  `local r = fn(); if type(r) == "table" then await r end` inside `pcall`, so
  `t.err(async function() await aio.read("missing") end, "not found")` works
  identically for async functions.
- **Unobserved background task errors:** any detached child task spawned inside
  a test and left unawaited still surfaces its error at chunk exit via the VM's
  `task.drain` (failing the file cleanly).
- **Async tracebacks:** because `task.lua` runs task coroutines via
  `coroutine.resume` (which unwinds the coroutine before `await r` re-raises),
  every assertion helper (`t.ok`, `t.eq`, `t.ne`, `t.near`, `t.err`, `t.fail`)
  captures `debug.traceback(nil, 2)` **inside the assertion while the coroutine
  stack is still live** and attaches it to the structured error object, so
  failing assertions inside `async function` helpers report their full live
  call stack.

Assertions:

- `t.ok(cond [, msg])` — fails if `cond` is falsy.
- `t.eq(actual, expected [, msg])` — deep structural equality on tables
  (handles cycles, mixed array/hash keys, `NaN` inequality, distinct int/float
  handling matching mahina `==` with type noted if mismatching, and formats a
  compact diff on failure).
- `t.ne(actual, unexpected [, msg])` — fails if deeply equal.
- `t.near(actual, expected, tol [, msg])` — fails if `math.abs(actual -
  expected) > tol` or either is NaN.
- `t.err(fn [, substr_or_re [, msg]])` — calls `fn()` (and awaits if it returns
  a task) under `pcall`; fails if it succeeds or if the error string does not
  match the optional substring (or compiled `Regex`).
- `t.fail(msg)` — unconditional failure.
- `t.skip(name, fn)` (or `t.skip(reason)` called inside a test body) — marks
  the case skipped without failing the suite.

### 3.4 Isolation, event transport, replay equivalence, timeouts, and platforms

**Between test files: one child `mahina` process (fresh VM) per file.**

An in-process worker-thread pool with one `Vm` per thread is **not** sound in
mahina today:

- `RealSystem` (`src/host_system.zig:144,168,1141`) shares the OS process
  working directory (`Io.Dir.cwd()`). Any test calling `os.chdir` would corrupt
  relative file opens and `require`s in every concurrent test file.
- A hung test (infinite loop or blocked `proc.run`) cannot be safely cancelled
  on a thread without leaking or corrupting process heap; a child process in
  its own process group (POSIX) or Job Object (Windows) can be cleanly
  interrupted and then terminated, reaping all grandchildren.
- A panic or crash in one test file must report as a single failed file, never
  abort the rest of the suite.

**How `test_harness.mah` sends events to the parent — and why replay takes the
exact same path:**

Any difference in allocated heap objects (`GcHeader.id`), GC pacing,
`safepoint_seq`, or `effect_log` entries between a recorded run and a replay
run breaks replay. Therefore `src/test_harness.mah` has **no**
`if worker_mode` branch, reads **no** environment variables, and never calls
`clock()` or `io.open`:

1. Two internal host natives (prefixed `@`, installed on every VM regardless of
   mode or `--system`, excluded from `stdlib_db` user-visible entries) form the
   only boundary between `test_harness.mah` and the host:
   - **`@testing_config()`** returns `(file, filters, list_only, fail_fast)`
     from `vm.test_config`. Under `mahina test --worker`, the CLI populates
     `vm.test_config` from the runner flags; in standalone `mahina`, it uses
     defaults (`file = script`, `filters = {}`, `list_only = false`,
     `fail_fast = false`); in **replay** (`mahina viz --replay` / `mahina dap`),
     the replay loader populates the **exact same `vm.test_config`** from
     `run.json` before `vm.start`. Both recorded and replayed runs therefore
     allocate identical strings/tables and take identical branches.
   - **`@testing_emit(kind, name, location, message, traceback)`** is a **pure
     host observation sink** (identical in spirit to `Vm.out` for `print`): it
     returns `nil`, allocates **zero** VM heap objects, and logs **zero**
     effects. `test_harness.mah` always builds the exact same arguments and
     calls `@testing_emit(...)` on `case_start`, `case_pass`, `case_fail`,
     `case_skip`, and `case_list`.
2. **Host-side sink dispatch (completely invisible to the VM):**
   - In **`mahina test --worker`**: `vm.test_event_sink` flushes `mahina.io`
     stdout/stderr, stamps the live `vm.safepoint_seq` and host-measured
     per-case monotonic duration (never calling VM `clock()`, so zero clock
     effects enter `effect_log`), increments `vm.test_summary`, and writes one
     JSON line to the dedicated event pipe inherited from the parent (completely
     separate from stdout/stderr, so a test's `print()` never corrupts events).
   - In **standalone `mahina foo_test.mah`**: `vm.test_event_sink` increments
     `vm.test_summary` and formats human pass/fail lines to stderr.
   - In **replay (`mahina viz --replay`, `mahina dap` `effectsFile`, wasm)**:
     `vm.test_event_sink` is `null` (no-op). The VM executes the exact same
     bytecode, object allocations, `GcHeader.id`s, GC cycles, `safepoint_seq`,
     and `effect_log` cursor as the recorded worker run.

**Per-file `--timeout`: interrupt first, save recording, then kill:**

A hang is one of the highest-value failures to replay; killing the worker with
`SIGKILL` immediately would lose the in-memory `effect_log`. Timeout escalation
therefore runs in three stages:

1. **Stage 1 — Graceful VM interrupt:** When the per-file deadline expires, the
   parent signals the worker to interrupt its VM (`SIGTERM` to `-pgid` on
   POSIX; signalling the worker's cancel event/pipe on Windows). The worker's
   `SIGTERM` handler (POSIX, async-signal-safe) or cancel-waiter thread
   (Windows) calls `vm.heap.requestInterrupt()`. Every tier-0 safepoint,
   tier-1a/1b back-edge, and regex match loop (`PollHook` → `Vm.pollInterrupt`)
   unwinds with non-catchable `Error.Interrupted` (and `aio.wait` wakes early
   on interrupt; `SIGTERM` to `-pgid` also unblocks any child in `proc.run`).
2. **Stage 2 — Save recording grace window (2 seconds):** On `Error.Interrupted`
   (or `Error.EffectLogLimit`), the worker does **not** abort without writing
   artifacts: it emits a timed-out `case_fail` event with `fail_safepoint =
   vm.safepoint_seq`, serializes `effects.mahinaeff` and `run.json` (with
   `timed_out = true`) when `--record` is active, flushes the event pipe, and
   exits `1`. The parent waits up to **2 seconds** (enough to flush up to 16
   MiB of effects; finishes immediately as soon as the worker exits).
3. **Stage 3 — Hard kill fallback:** If the worker is still alive after the 2 s
   grace window (e.g. stuck in an uninterruptible syscall), the parent hard-kills
   the entire process tree (`kill(-pid, SIGKILL)` on POSIX;
   `TerminateJobObject` on Windows), reaps all processes, and reports the
   timeout (noting `"recording not saved: worker required hard kill"` when
   `--record` was on).

**Parallelism and within-file order:**

- **Parallelism:** bounded worker pool sized to `-j N` (default: host CPU
  count; `-j 1` runs serially). Process spawn overhead on Linux is ~1–3 ms per
  file. The parent concurrently drains each active worker's stdout pipe, stderr
  pipe, and event pipe so chatty tests never deadlock.
- **Within a file:** cases run sequentially in call order inside that file's
  fresh VM. If a test calls `os.exit` or crashes, the parent reports the file
  as failed/aborted without affecting other files.

**Platform support (Linux, macOS, Windows):**

| Capability | Linux & macOS (POSIX) | Windows |
|---|---|---|
| Discovery, filters, `--list`, JSON/text output, standalone `mahina foo_test.mah` | Full (Phase 5) | Full (Phase 5) |
| Parallel worker pool (`-j N`) | Full: `posix.fork`/`execv` + `posix.poll` over stdout, stderr, and event pipe (`--event-fd <N>`) | Full: `CreateProcessW` / `std.process.spawn` with inherited event pipe handle and per-worker reader threads (compiles cleanly in `just cli` 6-target release build) |
| Process-tree isolation & reaping grandchildren | Own process group (`setpgid(0, 0)`), signalled via `kill(-pid, ...)` | Win32 **Job Object** per worker (`CreateJobObjectW` + `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` + `AssignProcessToJobObject`, hard-killed via `TerminateJobObject`) |
| Graceful `--timeout` interrupt + save recording before hard kill | `SIGTERM` to `-pgid` → async-signal-safe `vm.heap.requestInterrupt()` → 2 s grace → `SIGKILL` to `-pgid` | Inherited cancel pipe/event (`--cancel-handle <H>`) watched by a worker thread → `vm.heap.requestInterrupt()` → 2 s grace → `TerminateJobObject` |
| Ctrl-C (`SIGINT`) cleanup of active workers | Parent forwards `SIGTERM` to all active worker process groups, brief grace, then `SIGKILL` | Job Object `KILL_ON_JOB_CLOSE` ensures all workers and grandchildren terminate when the parent exits |

Note: Linux is tested live on CI/dev; macOS and Windows builds are verified by
cross-compilation (`zig build -Dtarget=...` / `just cli`), with POSIX semantics
shared verbatim between Linux and macOS.

### 3.5 Output, filters, and exit codes

**Flags:**

| Flag | Meaning |
|---|---|
| `-f, --filter <substr>` | Run only cases whose `<file>::<case>` contains `<substr>` (repeatable = OR) |
| `-j, --jobs <N>` | Max concurrent test files (default: CPU count) |
| `--timeout <secs>` | Per-file timeout in seconds (default: `60`, `0` = unlimited) |
| `-x, --fail-fast` | Stop launching new files and remaining cases after the first failure |
| `-v, --verbose` | Print every case with duration and show captured stdout/stderr even on pass |
| `--list` | Print matched `<file>::<case>` names without running test bodies (checked at `t.test` / `t.skip`) |
| `--format <text\|json>` | Human summary (default) or newline-delimited JSON events for CI / editors |
| `--record` | Opt-in (Q5 = A): record runs in effect-record mode; keep recordings on disk for failures and timeouts (§3.7) |
| `--record-dir <dir>` | Where failure recordings are written (default: `.mahina-test-recordings`) |
| `--trace`, `--jit-native`, `--lua-io-errors`, `--system <groups>` | Forwarded to every worker VM |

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
failure happens inside a helper. Inside `t.test(name, fn)`, the harness instead
runs each case via `xpcall(run_body, capture_traceback)` (where `run_body`
calls `fn()` and `await`s any returned task):

1. Assertions capture `debug.traceback(nil, 2)` live (preserving the full call
   stack even inside an `async function` coroutine before `coroutine.resume`
   unwinds it) and raise `error(structured_err, 2)` so the fault location
   points at the user's assertion line, not inside `testing.eq`.
2. For non-assertion errors, `capture_traceback` invokes `debug.traceback`
   **before** stack unwind (`src/stdlib/debug.zig:10`) and strips the trailing
   harness runner frames, keeping only user frames from the failing expression
   up to the test body.
3. The CLI prints:
   - `FAIL tools/test_hashgate.mah :: bytes.equal`
   - `  at tools/test_hashgate.mah:25` (plus the source line read from disk
     when available, so editors like Zed jump directly on click)
   - structured message (for `t.eq`: expected vs actual, with cycle-safe
     pretty-printing and a line/key diff for multiline strings or tables)
   - filtered stack traceback whenever depth > 1 (helper or code-under-test
     error)
   - captured stdout/stderr if non-empty.

### 3.7 Recording failing and timed-out tests for `mahina viz` and `mahina dap`

Because mahina's deterministic effect log (doc 04) and time-travel debugger
(doc 86) already exist, `mahina test --record` (opt-in, Q5 = A) can preserve
the **exact failing or timed-out run** — including flaky failures caused by
`clock`, `random`, `os.getenv`, files, or `proc.run` — for offline time-travel
inspection.

**How recording works:**

1. When `--record` is passed, each worker starts its VM in
   `effect_mode = .record` with an effect-log cap (default 16 MiB, configurable
   via `--effect-log-limit`).
2. Passing files discard their in-memory effect log — zero disk writes on a
   green run.
3. On any failure or graceful `--timeout` interrupt (§3.4) in a file, the
   worker writes a recording directory under `<record-dir>/<sanitized-file>/`:
   - `effects.mahinaeff` — standard binschema `EffectFile` (`src/effectser.zig`).
   - `run.json` — complete execution manifest holding **everything that changes
     execution** plus SHA-256 hashes of every loaded source file:
     ```json
     {
       "schema": 1,
       "mahina_version": "0.2.0",
       "mahina_commit": "<sha>",
       "file": "tools/test_hashgate.mah",
       "cwd": "/abs/path/to/repo",
       "argv": ["tools/test_hashgate.mah"],
       "system_groups": ["files", "stdio", "env", "time", "clock", "random"],
       "engine_flags": {
         "lua_io_errors": false,
         "trace": false,
         "jit_native": false,
         "effect_log_limit": 16777216
       },
       "test_config": {
         "filters": ["bytes.equal"],
         "fail_fast": false,
         "list_only": false
       },
       "package_map": { "...serialized PackageMap (owners, roots, deps, resolved)..." },
       "sources": [
         { "path": "tools/test_hashgate.mah", "sha256": "<hex>" },
         { "path": "tools/hashgate.mah", "sha256": "<hex>" }
       ],
       "timed_out": false,
       "failed_cases": [
         { "name": "bytes.equal", "start_safepoint": 1204, "fail_safepoint": 1482, "location": "tools/test_hashgate.mah:25", "message": "..." }
       ]
     }
     ```
     `sources` covers the test entry file and every `.mah`/`.lua` chunk loaded
     via `require`/`dofile`/`loadfile` during the run (`vm.loaded_chunks` +
     root script), hashed with `std.crypto.sha2.Sha256`.
4. **Source-hash verification on replay:** before replaying a recording,
   `mahina viz --replay` and `mahina dap` hash every path in `run.json.sources`
   on disk and compare against the recorded `sha256`. If any file is missing or
   has changed, replay **refuses with an explicit error** naming the modified
   file(s), rather than producing cryptic `EffectKindMismatch` or shifted
   safepoints.
5. The failure output prints the exact commands to inspect it:
   ```text
     recording: .mahina-test-recordings/tools_test_hashgate/
     replay in viz: mahina viz --replay .mahina-test-recordings/tools_test_hashgate
     debug in DAP:  set "effectsFile": ".mahina-test-recordings/tools_test_hashgate/effects.mahinaeff"
   ```
6. **Unrecordable operations (doc 75 Q1):** `proc.spawn` (prior to doc 95 Phase
   3's recording support) and `inherit` stdio cannot be recorded ("a recording
   never contains something unreplayable"). Under `--record`, hitting an
   unrecordable call raises the standard record-mode error naming the call.

**General replay additions needed in `mahina viz` and `mahina dap` (Phase 6):**
These are general features useful for any `mahina --emit-effects` run, not
test-specific hacks (Rule Z-6):

- **`wasm_entry.zig` (`mahina_replay`):** currently hardcodes
  `playground_groups` (`clock,random`, line 547). Extend it to accept the
  recorded `system_groups` bitmask (so object IDs match the CLI run; `.replay`
  never calls host syscalls even when `files`/`os`/`proc` natives are
  installed), `lua_io_errors`, optional `test_config` (`file`, `filters`,
  `list_only`, `fail_fast`), and serialized `PackageMap` metadata (doc 92 Phase
  1) for multi-file projects.
- **`mahina viz --replay <recording-dir | effects.mahinaeff>`** (`src/viz_server.zig`,
  `src/main.zig`): verifies `run.json.sources` SHA-256 hashes, serves the
  project sources plus the saved `.mahinaeff` and `run.json` (`system_groups`,
  `engine_flags`, `test_config`, `package_map`, `fail_safepoint`), and opens
  the browser visualiser directly in step-replay mode positioned on the failing
  assertion (or timeout interrupt safepoint).
- **`mahina dap` (`src/dap/adapter.zig`):** add an optional `effectsFile` (or
  `recordingDir`, loading sibling `run.json` automatically and verifying source
  hashes) and `stopAtSafepoint` field to `LaunchConfig`. When set, the adapter
  configures `system_groups`, `lua_io_errors`, `test_config`, and `PackageMap`
  from `run.json` and runs `Session` in `.replay` mode over the saved
  `EffectLog` (reusing doc 86 P4's keyframe/history replay engine) to the
  failure stop, enabling `stepBack`, `reverseContinue`, variable inspection,
  and `evaluate` over the recorded failure without re-running any external side
  effects.

### 3.8 Determinism, embedding, wasm, and cost

- **Determinism and replay:** `testing` is pure mahina plus the zero-effect
  host observation sink (`@testing_emit`) and deterministic `vm.test_config`
  (`@testing_config`). The runner executes files in deterministic sorted
  discovery order for reporting; parallel execution affects only wall-clock
  completion time, not assertions or saved recordings. A saved failing or
  timed-out recording replays byte-identically on CLI, DAP, and wasm.
- **Embedding and wasm:** `mahina test` is a CLI subcommand (`src/test_cli.zig`,
  like `fmt_cli.zig` and `viz_server.zig`) and is **not** linked into
  `libmahina` or `wasm32`. Only the ~200-line embedded `test_harness.mah`
  (~5 KiB, lazily compiled only when `require("testing")` is called) enters
  `libmahina`/wasm.
- **Cost:** ~700–1,000 lines of Zig (`src/test_cli.zig` + POSIX/Windows worker
  spawning + `viz`/`dap` replay wiring) and ~200 lines of pure mahina
  (`src/test_harness.mah`). Zero runtime cost for non-test runs; ~1–3 ms per
  test file spawn overhead on Linux.

---

## Phasing and landing order

Landing order: **1 → 2 → 3 → 5 → 4 → 6**. Each phase is its own commit with
tests. Object type numbers, keyframe wire tags, and format versions are
provisional until docs 93, 94, and 95 land ahead of doc 96.

1. **Phase 1 — `src/regex/` pure Zig engine:** parser, compile limits,
   vendored Unicode 16.0.0 `CaseFolding.txt` (`C + S`) + generator update, NFA
   compiler, PikeVM with `PollHook`, leftmost-first + UTF-8 code-point tests,
   single-search `O(N * M)` step-bound tests, and quadratic global-iteration
   (`a.*b|a`) step-count test.
2. **Phase 2 — `regex` VM, GC pacing, keyframes, and LSP:** provisional
   `ObjectType.regex`, `vm.regex_metatable`, `Vm.pollInterrupt` +
   `DebugHooks.native_poll` / `Session.nativePoll`, off-heap LRU cache on
   `vm.gpa`, cache-invisible GC byte-debt charging, lean `Match` table
   (`group_count`, `starts`, `finishes`, conditional `named`),
   `src/stdlib/regex.zig`, `pkg_resolve.builtin_modules`, `src/lsp/` built-in +
   `require("<builtin>")` support, `schema/trace.json` `HeapRegex`,
   `keyframeser.zig`, inventory CSV + `docs/differences-from-lua.md`, 8-mode +
   wasm tests, and ReleaseFast `matches` throughput/allocation benchmark.
3. **Phase 3 — lazy DFA + prefix prefilter:** UTF-8 forward leftmost-first lazy
   DFA + anchored reverse lazy DFA for `match_start` + full-subject bounds to
   PikeVM, bounded 256 KiB transient cache + fallback, literal prefix skip,
   outside-window boundary tests (`\b`/`^`/`$`/`\A`/`\z`), differential fuzz
   against PikeVM, and ReleaseFast `matches` re-measurement.
4. **Phase 5 — `mahina test` core** *(lands 4th)*: embedded lazy-loaded
   `testing` (`src/test_harness.mah`), immediate execution, `async function`
   driving via `await`, `@testing_config`/`@testing_emit` replay-identical
   sink, `src/lsp/` `testing` support, `src/test_cli.zig` discovery +
   POSIX/Windows worker pool + graceful interrupt-before-kill `--timeout`,
   filters, diffs, live tracebacks, JSON output, CLI non-zero exit on
   standalone failure; switch `just test-tools` to `mahina test` over the four
   fast tool tests and `just fuzz` to `mahina test --timeout 300
   tools/test_fuzz_jit.mah`, retiring `tools/lib/test.mah`.
5. **Phase 4 — `std/args` public interface** *(lands 5th)*: upgrade
   `tools/lib/args.mah` to the §2.2 spec with full test coverage and migrate
   repo callers; publish as `std/args@1.0.0` once doc 92 Phase 5 lands.
6. **Phase 6 — failure recording + replay:** `mahina test --record` writing
   `effects.mahinaeff` + full `run.json` (with filters, engine flags, groups,
   package map, and source SHA-256 hashes) on failure and `--timeout`, replay
   source-hash enforcement, `wasm_entry.zig` `mahina_replay` parameters,
   `mahina viz --replay`, and `mahina dap` `effectsFile` launch.

---

## Decisions (Q1–Q5 resolved)

All five design questions were reviewed and settled by `@kind-weasel`
(2026-12-28):

1. **Q1 → Option A (`regex`):** top-level built-in Zig module `regex`, reserved
   in `pkg_resolve.builtin_modules` and `interp.builtin_global_names`.
2. **Q2 → Option A (ASCII shorthands):** `\d`, `\w`, `\s`, `\b` are ASCII by
   default (`[0-9]`, `[A-Za-z0-9_]`, `[ \t\n\r\f\v]`), emitting zero
   `unicode_version` effects for case-sensitive patterns. (`.` and `[...]`
   remain full Unicode scalar values; `(?i)` uses Unicode 16.0.0
   `CaseFolding.txt` `C + S`.)
3. **Q3 → Option A (`std/args` package):** pure-mahina package kept in
   `tools/lib/args.mah` until doc 92's package registry works, then published
   as `std/args@1.0.0`.
4. **Q4 → Option A (built-in `testing`):** embedded pure-mahina module listed
   in `pkg_resolve.builtin_modules` and lazily loaded on `require("testing")`,
   supported uniformly by `mahina`, `mahina test`, `mahina viz`, `mahina dap`,
   and `mahina lsp`.
5. **Q5 → Option A (opt-in `--record`):** failure recording is off by default
   and enabled explicitly with `mahina test --record`.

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
- `docs/design/94-bytes.md` — GC byte-debt pacing (`stringUnits` / `byte_debt`)
- `docs/design/95-process-jobs.md` — async process jobs awaited in tests
- `tools/lib/args.mah`, `tools/lib/test.mah`, `tools/lib/corpus.mah`, `tools/jit_board.mah`, `tools/glue-census.mah`
