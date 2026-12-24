# 76 — Global declarations, attributes and frozen tables — Design

Status: in progress (Phases 0, 2 and 3 landed)
Owner: Bart
Last updated: 2026-12-24

## Implementation status

Tracking the gap between this design and what's on master. Tick items as they
land; move whole phases to Done once everything inside them is checked.

### Done

- [x] **D1 — follow Lua 5.5** (§2): decided 2026-10-30 — global declarations
  as Lua 5.5 §3.3.7 has them, as written. `_G.x` stays for code coming from
  Lua, and the resolver already reads it as the global `x` (doc 74).
- [x] **D2 — `global` is reserved** (§3.1): decided 2026-10-30 — a reserved
  word outright, with no contextual escape. Note: 5.5's default build defines
  `LUA_COMPAT_GLOBAL` (`luaconf.h`), which keeps `global` usable as a name
  where a declaration can't start, so reserving it outright is stricter than
  stock 5.5. A program using `global` as a name adjusts.
- [x] **D3 — const is not frozen** (§4, §5): decided 2026-10-31 — `<const>`
  forbids assigning the variable again and nothing else, as in Lua and JS.
  Freezing a table is a separate run-time call, `table.freeze`, as Luau's and
  JS `Object.freeze`: shallow, permanent, for every holder. A deep freeze is
  the program calling it recursively.
- [x] **D4 — one change** (§Phasing): decided 2026-10-31 — attributes
  (`<const>`, `<close>`) land with `global`, not separately.
- [x] **D5 — the generic `for` takes a closing value** (§6.3): decided
  2026-11-01 — four values, as 5.4 and 5.5; the fourth is closed like a
  `<close>` variable when the loop ends, by any route.
- [x] **D6 — `for` control variables are read-only** (§3.4): decided
  2026-11-01 — as 5.5: the numeric `for`'s variable and the generic `for`'s
  first variable are `<const>` inside the loop body.
- [x] **D7 — `table.clone`** (§5.5): decided 2026-11-01 — added with
  `table.freeze`, as Luau's.
- [x] **D8 — `<const>` locals with a constant value are folded** (§4.2):
  decided 2026-11-01 — as 5.4: no register, the constant in every use.
- [x] **Phase 0 — syntax.** `global` reserved; attributes on `local` and
  `global` names (prefix and postfix); `global *`, `global <attrib> *`,
  `global function`; the AST to carry them (§3).
- [x] **Phase 2 — `global x = v` and `global function f`** raise a run-time
  error when the global is already non-nil (§3.3).
- [x] **Phase 3 — `<close>`.** Scope exit, `break`, `return`, error unwind
  through `pcall`, `coroutine.close`, a coroutine dying; the generic
  `for`'s closing value via `tfor_prep`; `io.lines`'s file closed by it
  (§6).
- [x] **Phase 4 — `table.freeze` / `table.isfrozen` / `table.clone`.**
  The table's `readonly` bit; every store path checks it, the JIT's
  included; keyframes carry it; inventory rows (§5).
- [x] **Phase 5 — language server.** The keyword, attributes and
  declarations in completion, semantic tokens, hover, definition and rename;
  the strict-scope errors as diagnostics (§7).

### Outstanding

- [ ] **Phase 1 — the resolver owns the declarations.** Global declarations
  as scoped bindings; the strict scope; `<const>` checks, `for` control
  variables included; undeclared names and assignments to a const as
  compile errors; the compiler reads it all from the resolver (§3.2, §3.4,
  §4).
  - [x] all of the above
  - [x] constant `<const>` locals folded (D8, §4.2)
- [ ] **Phase 3b — `<close>` in traces** (§6.4).
  - [x] `tbc`, `tfor_prep`, `close` and `ret_close` recorded while the
    values are nil or false, so loops with a generic `for` inside stay
    native
  - [ ] a value with a `__close` recorded as the call, not an abort:
    general metamethod recording, doc 77 (its Phase 5)
- [ ] **`<close>` gaps against 5.4** (§6.2, §6.5, TODO.md).
  - [x] pending closes run on an uncaught top-level error
  - [x] a `__close` that yields (doc 68 P2: a Lua `__close` runs as a
    continuation frame)
  - [ ] frame-by-frame unwind in `Vm.closeUnwound`, so Lua `__close`
    handlers run after a stack overflow (§6.5, §8)
- [ ] **Phase 6 — measured.** A table-store benchmark before and after the
  `readonly` check, and the suite (`just bench`) (§5.4).
  - [x] store microbenchmarks, user instructions, local (§5.4)
  - [ ] `just bench` on the pinned profile pool
  - [ ] a decision on the tier-0 residue (§5.4: header byte order, the
    `set_global` check)

## 1. Why this exists

A mahina program has no way to say "this is meant to be a global": any name
not declared `local` is one, and a typo is a global read that the compiler can
only warn about. Lua 5.5 adds global declarations for exactly this: inside the
scope of one, every free name must be declared, so a typo is a compile error,
and a whole chunk can opt in by starting with one. Bart's direction (TODO.md,
2026-10-30) is to follow 5.5 rather than invent a variant, because a standard
nobody follows is pointless.

5.5's declarations carry Lua 5.4's attributes (`<const>`, `<close>`), which
mahina has none of yet, so they come in the same change (D4). Attributes
raised what const should mean for a table; the answer (D3) is that const is
about the variable, and making a table unwritable is `table.freeze`, which
this doc also covers.

This doc is the contract for the syntax, the scoping and error rules, the
run-time behaviour of `<close>` and frozen tables, and their cost.

## 2. Goals

- Lua 5.5 §3.3.7 global declarations, as written: a program written for 5.5
  that uses them compiles and behaves the same in mahina.
- Lua 5.4/5.5 attributes on locals and globals: `<const>` and `<close>`.
- `table.freeze` / `table.isfrozen` with Luau's semantics.
- One scoping model: the resolver (doc 74 §6.3) owns declarations, const-ness
  and the strict scope; the compiler and the language server both read it.
- No cost to programs that use none of it, beyond one bit test per table
  store (measured, §5.4).

## Non-goals

- `_ENV`. mahina has none (the globals table is the one `_G` holds); 5.5's
  text explains globals through `_ENV`, and nothing here depends on it.
- Deep freezing, or freezing anything but tables (D3).
- A const that freezes (D3). `local t <const> = {}; t.x = 1` is allowed.
- The rest of 5.5 (named vararg tables, `table.create`, …), except the
  `for` changes (D5, D6).

## 3. Global declarations

### 3.1 Syntax

As 5.5 §3.3.7 and §9:

```
stat ::= global attnamelist ['=' explist]
       | global [attrib] '*'
       | global function Name funcbody
       | local attnamelist ['=' explist]
attnamelist ::= [attrib] Name [attrib] {',' Name [attrib]}
attrib ::= '<' Name '>'
```

`global` joins the reserved words (D2). The attribute names are `const` and
`close`; any other is a compile error. A prefixed attribute applies to every
name in the list, a postfixed one to its own name. `<close>` is for locals
only. A list holds at most one to-be-closed variable (5.4's rule, which 5.5
keeps).

### 3.2 Scoping

- Every chunk starts with an implicit `global *`: with no declaration in
  scope, any free name is a global, as today.
- A declaration's scope starts at the next statement and runs to the end of
  the innermost block, like a `local`'s; it shadows any declaration of the
  same name in scope.
- Inside the scope of any explicit `global` declaration, the implicit
  default no longer applies: a free name that no `local` and no `global`
  declares is a **compile error**. `global *` declares every name not
  declared so far; `global <const> *` declares them read-only.
- Host-installed globals are not special: inside a strict scope, `print`
  must be declared too (`global print`, or `global <const> *` at the top).
  That is 5.5's rule.
- Declarations are compile-time only. `_G.x = 1` still writes `x`, const or
  not; another chunk or function can change any global.

In the resolver (doc 74 §6.3) a declared global becomes a scope entry, like
a local's; its uses resolve to it by the usual innermost-wins rule. The
entry points at the global's one binding, so every declaration and use of
`x` stays one name in the symbol index (`navigation.globalNamed`), not a
binding per declaration. The undefined-global *warning*
(`compiler.zig` `warnUnknownGlobals`) stays for code outside any declaration;
inside one, the same situation is the error above.

### 3.3 Initialization

- `global x` with no value leaves `x` as it is (a local starts as `nil`).
- `global x = v` raises a run-time error if `x` is already non-nil, then
  assigns. With several names, the values are all evaluated first, then the
  names are checked and assigned one at a time, last name first, as 5.5's
  `initglobal` does: in `global a, b = 1, 2` with `a` already set, `b` is
  assigned before `a`'s check raises.
- `global function f () … end` is `global f; global f = function () … end`:
  the same error if `f` is set.

Bytecode: a `def_global` that loads the slot (the doc 62 slot hint applies),
raises `global 'x' already defined` when non-nil, and stores. The recorder
treats it as `get_global`, a guard that the value is nil, and `set_global`.

### 3.4 Read-only `for` variables (D6)

As 5.5 §3.3.5: the numeric `for`'s variable is a read-only (`const`) local of
the loop body, and so is the generic `for`'s first variable, the control
variable. The generic `for`'s other variables stay ordinary locals. An
assignment to a read-only one is the same compile error as for any
`<const>` (§4.1). A body that wants to change the value copies it into a
local first.

## 4. `<const>`

### 4.1 Meaning

A `<const>` local or global cannot be assigned after its declaration: `x = …`,
`x += …` and `function x()` on it are compile errors, found by the resolver
(it knows which binding each assignment hits). What the variable holds is
untouched (D3). A `<const>` local without an initializer is allowed and is
`nil` for good, as in 5.4; a `<const>` global without one declares a
read-only global name. For a global, only this chunk's
syntax is bound; `_G.x = 1` and other chunks may still write it.

### 4.2 Constants (D8)

As 5.4: a `<const>` local whose initializer is a constant expression (nil, a
boolean, a number, a string) compiles as that constant, with no register,
folded into every use. It changes nothing a program can see and saves a
register and a move. The resolver marks the binding; the compiler emits the
constant where it would read the register. A closure capturing it gets the
constant too, not an upvalue. A `<const>` global is never folded: another
chunk may write it (§4.1).

What folds, exactly (`Binding.value`, `resolve.zig`): `nil`, a boolean, a
number with an optional minus, a string, or the name of a local that folds
itself, through parentheses. As in 5.4, a statement folds only when it has
one value per name: `local a <const>, b = 1` folds nothing. A folded name is
its literal everywhere the compiler looks for one, so `x * N` takes the
constant-operand form and `t[S]` a `get_field`. A folded string's escapes are
still checked at its declaration, used or not.

At a REPL's top level (doc 75 §6) a folded local still gets its cell: the
line's own uses fold, and later lines, which see it as an outer local, read
the cell.

## 5. Frozen tables

### 5.1 Meaning (Luau's)

- `table.freeze(t)` freezes `t` in place and returns it. After that, any
  attempt to change it raises an error: a field store (`t.x = v`, `t[k] = v`,
  including through `rawset`), any `table` library function that writes it
  (`insert`, `remove`, `move` into it, `sort`), and `setmetatable(t, …)`.
- It errors if `t` is already frozen, or if its metatable is protected (has a
  `__metatable` field), as Luau's does.
- Shallow: the keys, the values and the metatable keep their own state.
- Permanent: there is no unfreeze. `table.isfrozen(t)` reports it.
- Only a store that would assign checks it. Luau's `luaV_settable` tests
  `readonly` at the raw store, after the `__newindex` lookup, so a store of
  an absent key into a frozen table with a `__newindex` dispatches to it,
  and so does ours (`Vm.indexSet`).
- The order of the other checks is Luau's too: `rawset` checks first;
  `setmetatable` checks the protected metatable, then `readonly`;
  `insert`/`remove`/`move` check their arguments, then error at the first
  write; `sort` checks up front.
- Freezing `_G` is allowed; after it, every global assignment errors.
- The message is Luau's: "attempt to modify a readonly table".

### 5.2 Representation

A `readonly` bit (Luau's own name for it), in `GcFlags` in the object
header, not a field on `Table`. Not `frozen`: `ArrayPart.frozen` already
means the array lane is committed (doc 47), a different thing.

The header, not the table's padding, because every store already tests the
header's type byte. With `readonly` in the same 32-bit word,
`GcHeader.isWritableTable()` is one masked compare (type == table and
readonly clear), so the tier-0 fast lanes pay for the check exactly what
they paid for the type test it replaces. A bit next to `no_grid` would be a
second load from another field. The struct does not grow either way.

Keyframes carry it as `HeapTable.flags` bit 2 (`table_flag_readonly`,
`keyframeser.zig`), so a restored session refuses the same writes; a
`snapshot_format_version` bump. Freezing is deterministic, so replay needs
nothing else.

### 5.3 Every store path

Each checks the bit:

- tier 0: `set_index` and `set_field` take their fast lanes only through
  `isWritableTable()`; a frozen table falls to `Vm.indexSet`, which raises
  `Error.ReadonlyTable` at the raw store. `set_global`/`def_global` check the
  globals table.
- `rawset`, `setmetatable`, `table.insert`/`remove`/`move`/`sort`,
  `require`'s writes to `package.loaded`, and the `string.gmatch`/
  `string.codes` iterators' writes to their state table. That state is a
  table the program can reach and freeze; the fused gmatch fast path
  (`stralloc.zig`) reports a frozen state as a bad layout, so tier 0 runs
  the step and raises.
- the C API: `mh_global_set`, `mh_register_fn` and `mh_table_metatable_set`
  refuse with the same message; `mh_table_set` goes through `indexSet`.
  There is no C entry that freezes.
- the JIT. The recorder aborts (`readonly_table`) when the table it records
  a store into is frozen, and every store's `guard_table` carries
  `aux = GUARD_TABLE_WRITABLE`. `tropt` keys guards on `aux`, so a read's
  plain guard on the same table does not absorb a store's. The native code
  tests the header bit (`bt`): once in the entry prologue for a
  loop-invariant table, which every entry stub reaches, and at the guard for
  a table loaded in the loop. A read guard does not test it: reading a
  frozen table stays native. The bit cannot change during a native run:
  `table.freeze` is not a recorded builtin, so a call to it ends the trace,
  and every host call and C API entry bumps the host epoch.
- `set_index2` (the fused grid store) needs nothing. Grid inflation refuses
  frozen rows, so a grid's cells are never in a frozen table. A store
  through a frozen outer table that holds a grid writes a row, not the
  outer table; reassigning a row goes through `set_index` and is refused.

Fresh tables (constructors, `set_list`, `table.pack`, `table.create`) cannot
be frozen yet and need no check. Grid inflation and deflation (doc 14)
change a table's representation, not its contents, and stay allowed.

`table.clone` (§5.5) builds a fresh table and needs no check on its result.

### 5.4 Cost

The check is one byte test on a cache line every store already touches. The
budget: no table-store microbenchmark slower by more than noise in user
instructions, and `just bench` flat. Measured in Phase 6, on the pinned
profile pool.

Measured 2026-11-01 (ReleaseFast, `perf stat -e instructions:u`, bc80f7c
against 6b64d10), extra instructions per store:

| store | tier 0 | native |
|---|---|---|
| `t[i] = v`, in bounds | +1 (+0.7%) | ≈0 (+0.1%): hoisted to the prologue |
| `h.k = v`, `set_field` | +2 (+2.4%) | ≈0 |
| `h[k] = v`, string key | +1 (+0.4%) | +1 (+0.3%) |
| `g = v`, `set_global` | +4 (+2.9%) | +4 (+2.6%) |
| `row[j] = v`, a table per iteration | +1 (+0.7%) | +1.3 (+1.6%): one `bt` per row of 3, plus tier 0's share |
| append into a fresh table | +0.6% | +0.2% |

The native column started worse for per-iteration tables (+3.3%): a read's
plain `guard_table` and the store's writable one both survived. `tropt` now
keeps one guard per table and moves the bit up to it.

What is left is tier 0's. `isWritableTable()` adds an `and` to the type
test (the color byte sits between type and flags). Two ways to make it
free, both open:

- Swap `color` and `flags` in `GcHeader`, so one 16-bit compare tests
  "a table with no flag set". A pinned table would then take the slow
  lane, and a generational `remembered` bit would too, once it exists.
- `set_global`/`def_global` load the globals table to test it. Freezing
  `_G` could instead switch those two opcodes to checking handlers, so the
  common path pays nothing.

### 5.5 `table.clone` (D7)

Luau's: `table.clone(t)` returns a new table with the same keys, values and
metatable, never frozen, even if `t` was. Shallow. It errors if `t`'s
metatable is protected (has `__metatable`), as Luau's does
(`ltablib.cpp` `tclone`). Its argument is deflated from a grid first, as
every library function's is. Then the array and hash parts are copied as
they stand, capacity included, so the copy costs one allocation per part
and no rehash (`Table.clone`). A `table` library function, deterministic;
an inventory row.

## 6. `<close>`

### 6.1 Meaning (5.4 §3.3.8)

`local x <close> = v` marks `x` to be closed: when `x` goes out of scope,
however it does, `v`'s `__close` metamethod is called as `__close(v, err)`,
where `err` is the error object if an error caused the exit, else `nil`. `v`
must have a `__close` metamethod, or be `nil` or `false` (then nothing is
called); anything else is a run-time error at the declaration. Several
to-be-closed variables close in reverse order of declaration. An error in a
closing method is handled like an error where the variable was declared, and
the other pending closes still run.

### 6.2 Implementation

- A `tbc` instruction after the declaration checks `v`. Which registers are
  to-be-closed where is static: `Proto.tbc_vars` lists each one's register
  and pc range (`bytecode.TbcVar`), so the frame keeps no list and a
  function without one pays nothing.
- A new `close a` calls `__close` on every to-be-closed variable live there
  at or above `a`, newest first. `close_upvalues` stays its own instruction:
  most scopes close upvalues and no to-be-closed variable, and keeping them
  apart keeps that path as it was. Block ends and `break` emit `close` where
  a to-be-closed variable is in scope.
- A `return` in such a scope compiles to `ret_close`, which closes every
  live one after the values are evaluated, then is `ret`. A plain `ret`
  stays check-free.
- `close` and `ret_close` first test whether every value they would close is
  nil or false, and go on without a call when so: the generic `for`'s
  closing value (§6.3) nearly always is.
- Error unwind: the unwind to a `pcall`/`xpcall` frame (doc 68) runs the
  pending closes of every frame it discards, with the error, before handing
  the error over. An error raised in a `__close` replaces the error passed
  to the closes after it, as in 5.4. The closes run after `xpcall`'s message
  handler has seen the original error, and an error in a `__close` reaches
  the `xpcall` result without passing the handler again.
- `coroutine.close(co)` runs a suspended coroutine's pending closes (doc 73).
  **Deviation from 5.4:** a coroutine that dies of an error closes its
  pending variables as it dies, with the error. 5.4 leaves them pending
  until `coroutine.close`, which a program can forget; closing at death
  keeps "closed by any route" true.
- A Lua `__close` can yield, as in 5.4: the normal-exit close (`close`,
  `ret_close`) runs each Lua handler as a continuation frame (doc 68 P2), so
  a coroutine suspends mid-close and a keyframe can cut there. A native
  `__close` still runs as a nested call (`Vm.callClose`), and so do the
  closes an error runs while unwinding, which 5.4 also runs unyieldable.
- An error that nothing catches runs the pending closes before the program
  ends, as lua.c's `pcall` around the chunk does. `Vm.exec` does it, so
  `run`, `start`, a resumed run and a REPL line share it: it closes the main
  stack's frames top first with the error value (a bare fault's located
  message, as `pcall` gives), leaving the frames for the host's report,
  which gives that same value: a close can change what the fault's message
  is read from. An error a `__close` raises becomes the reported one; its
  traceback is the original fault's, since the close's frames are gone by
  then (lua.c's message handler runs again for it). Errors no `pcall` may catch (out of
  memory, an interrupt, `os.exit`) close nothing, as in 5.4.
- A Lua `__close` whose frame does not fit when its scope ends fails with a
  stack overflow, which is that handler's error like any other: the
  scope's other variables still close, with it (2026-12-24; until then they
  were skipped). After an overflow deeper in the program no Lua `__close`
  has room at all, since the failed frames stay while the handlers run;
  that is a known gap (TODO.md).
- An error that leaves an entry of the C API does the same (2026-12-24;
  until then the entry dropped the frames without closing them). Every
  entry settles through `Vm.escapeHostEntry` before it reports the error or
  unwinds: it closes the frames above the entry's own boundary, so an entry
  made from inside a host function leaves the outer entry's variables to the
  outer one. An error nothing may catch closes nothing, and one a `__close`
  raises (it calls `os.exit`) skips the closes after it and is what the
  entry ends with, both as under `pcall`.
- Determinism: closes run in a fixed order at fixed points; nothing new for
  replay.

### 6.3 The generic `for` (D5)

As 5.4 and 5.5: the explist is adjusted to four values; the fourth, the
closing value, behaves like a `<close>` variable of the loop and is closed
when the loop ends, by any route (normal end, `break`, `return`, error).
`nil` or `false` means nothing to close. It lets `for l in io.lines(f)`
close the file it opened (its 4th value; a file's `__close` closes it).

Only an explist that can have a fourth value gets a closing value: four or
more expressions, or a last expression that is a call or `...`
(`compiler.zig` `compileGenericFor`). `for k, v in next, t do` keeps today's
code. With one, the closing value takes the register below the control
registers, and the loop's entry jump becomes `tfor_prep a, aux`: it moves
the fourth value down to `R[a]`, checks it as `tbc` does, and jumps to the
test block. That is Lua 5.4's `OP_TFORPREP`, and one dispatch, as the entry
`jmp` was. A `close` at the loop's exit, where `break`s land too, closes it.
Per loop run (not per iteration) that costs one more result from the
explist's call, the `tfor_prep` check and the `close`. On tier 0, an
`ipairs` loop over an empty table runs about 90 more instructions per run
(≈ +4% on a microbenchmark made of short `pairs`/`ipairs` loops). The
dispatches themselves are tier 0's general cost (doc 69).

A to-be-closed `for` state is named `(for state)` in errors, as 5.4 names it.

The numeric `for`'s and the generic `for`'s first variable are read-only
(D6), so the loop's own registers cannot be reassigned by the body.

### 6.4 In traces

The recorder records `tbc`, `tfor_prep`, `close` and `ret_close` while the
values they would close are nil or false: it pins each one so (a guard on a
slot it loads), and the instructions record nothing else. A loop with a
generic `for` inside, or a function with a `<close>` local holding `nil`,
stays native. A value that has a `__close` aborts the recording, so such a
scope runs on tier 0. Recording the close as the call it is (a `__close`
lookup guard and a call, at the scope exit it happens at) is what's left
of Phase 3b.

### 6.5 Unwinding frame-by-frame before `__close` (stack overflow recovery)

Today `Vm.closeUnwound` (`src/interp.zig`) closes frames `lo .. top` top-first
while keeping **every** failed frame live on `Vm.frames` and holding its error
slot (`slot = self.stack_top`) above the highest failed window. A native
`__close` runs inline via `callNative`, so it needs no VM frame; any Lua
`__close` pushes a frame above `top` (`self.depth == max_call_depth` = 200) or
past `regCapacity()` (`stack_slots` = 65,536) and fails immediately with
`Error.StackOverflow` — whether the `<close>` local sits at depth 199 or depth 1.
Even if `stack_slots` filled up in deep callees, `closeUnwound`'s upfront check
(`slot + 1 + keep.len > self.regCapacity()`) fails before closing anything.

Lua 5.4 avoids this in `luaD_pcall` / `luaF_close` (`ldo.c`, `lfunc.c`):
`luaD_pcall` resets `L->ci` and `luaF_close` walks stack levels down to
`level`, closing open upvalues (`luaF_closeupval`) and adjusting `L->top` to
just above the level being closed before calling `callclosemethod`, while also
reserving error headroom (`EXTRA_STACK` = 5 slots, and `luaE_checkcstack`
allowing `LUAI_MAXCCALLS / 10 * 11` before `luaD_errerr`).

#### Where `TODO.md`'s proposal needs correction

1. **A Lua handler runs at depth `fi + 2`, not `fi`'s depth.** Dropping frames
   `[fi + 1 .. depth)` leaves `frames[fi]` at index `fi` (depth `fi + 1`), so
   `callClose` (`callValue`) pushes the `__close` frame at `fi + 1` (depth
   `fi + 2`). Whenever `fi == max_call_depth - 1` (`199`, depth `200`) — either
   because `ret_close`/`close` overflowed at depth 200 (`closeStep`) or
   because frame `199` already held an open `<close>` and called a function that
   tripped `depth >= max_call_depth` — `[200 .. 200)` is empty and drops nothing.
   Running a Lua `__close` from frame `199` requires error-depth slack (§8 Q1).
   The common case (`local o <close> = v; deep()`, `fi <= 198`) does recover all
   frames of `deep()`.
2. **Tracebacks are only captured for uncaught escapes, and only after
   `xpcall`.** Capturing a backtrace unconditionally before `closeUnwound` would
   violate zero-overhead caught errors and would miss `xpcall`'s ordering
   (`xpcall`'s message handler runs *before* frames drop).
3. **Register-file exhaustion in callers vs in `fi` itself.** Dropping frames
   above `fi` reclaims their register windows so `err_slot` and `__close`'s
   window fit below `65,536` whenever callers exhausted registers. If `fi`
   itself filled all `65,536` slots (e.g. via varargs or a `ret_close`
   multret span), dropping frames above `fi` frees nothing and `parkTemp` /
   `slot` in `tags`/`payloads` still overflows (§8 Q2).
4. **`capi_close_test.zig`'s test is at depth 200, not a shallow caller.**
   `src/capi_close_test.zig` (`"a __close with no room for its frame fails
   alone..."`) calls `at(197)` so `overflow()` itself sits at depth 200 with
   no frames above it. Dropping frames above `fi` leaves that test intact
   unless §8 Q1 adds depth slack.

#### Lazy traceback capture and `pcall` cost

Two separate pieces of `describeFault` (`src/interp.zig`) read live frames:

- **Fault message text (`synthErrorValue` / `faultText`)**: needed whenever a
  *bare runtime fault* (`pending_error == null`, e.g. `StackOverflow`,
  `TypeError`, `DivisionByZero`) is caught by `pcall`/`xpcall`, kills a
  coroutine, triggers `DebugHooks.onRaise`, or escapes uncaught with `<close>`
  handlers. For an ordinary `error(msg)` / `assert` / `badArg`,
  `raiseLocatedError` already set `pending_error` (reading only `callSiteAt(1)`,
  $O(1)$) and `synthErrorValue` is never called. Note that `synthErrorText`
  currently calls `describeFault`, which unconditionally runs `backtraceFrames`
  and throws `.frames` away; splitting `describeFault` into message synthesis
  (no `backtraceFrames` walk) and full fault reporting removes that wasted
  allocation on bare faults caught in a `pcall` loop too (§8 Q3), while an
  ordinary `error(msg)` caught by `pcall` in a loop stays at **zero**
  traceback allocation and identical instruction cost.
- **Traceback slice (`[]FaultFrame` + leaf site)**: captured **only** in
  `Vm.closeEscaped` (the sole funnel shared by `closeUncaught` for top-level
  chunks and `escapeHostEntry` for C-API / host-op entries), and **only** when
  `catchable(err)` and `holdsTbc(self.frames[entry_depth..self.depth])` are
  both true. Before `closeUnwound` drops any frame, `closeEscaped` stores the
  pre-unwind leaf metadata (`chunk`, `proto_id`, `line`, `start`, `end`,
  `self_located`, original fault message) and `backtraceFrames(gpa, .running)`
  into a VM-owned `uncaught_fault` cache (cleared on the next run, host entry,
  `abandonRun`, or `Vm.deinit`). Caught errors (`pcall`/`xpcall`),
  `coroutine.close`, dying coroutines (`catchInCoroutine`, `runSync` — which
  publish only `co.death`), and uncaught errors without `<close>` variables pay
  **zero** capture cost. Later, when `main.zig`, `repl.zig`, `capi.zig`, or
  `hostops.zig` calls `describeFault`, it returns the captured `frames` and leaf
  location while still rendering `self.pending_error` (preserving §6.2: a
  `__close` that raises replaces the message while keeping the original fault's
  traceback). Because `closeEscaped` has already unwound `[entry_depth ..
  depth)`, `uncaughtToString` (`renderUncaughtError`) runs any error object's
  `__tostring` at `entry_depth` instead of immediately failing with a second
  `StackOverflow`.

#### Order of unwinding across all paths

Inside `closeUnwound(lo, err, keep, at_fault)` (`i` descending from `top - 1`
down to `lo`), before `closeFrameVars(i, ...)` runs on any frame `i` that holds
`tbc_vars`:

1. Read `fpc = if ((at_fault and i == top - 1) or f.in_flight) f.pc else f.pc -| 1`
   and **`cursor = self.closeCursor(i, self.depth)` before dropping frame
   `i + 1`**. (`closeCursor` checks `frames[i + 1].ctl.cont == .finish_op` to
   skip the variable already closing in `closeStep`; dropping `i + 1` first
   would make `closeCursor` return `null` and run that `__close` a second time.)
2. Drop `[i + 1 .. self.depth)`:
   - `new_top = frames[i].base + frames[i].closure.proto.num_registers` (never
     dropping `frames[i]`'s own `varargs`, which reside below `frames[i].base`).
     Pending multret values at `ret_close` above `new_top` are discarded since
     unwinding never executes `ret`.
   - `self.closeUpvaluesFrom(new_top)` closes and detaches every open upvalue
     belonging to discarded frames `[i + 1 ..)` *before* their stack slots are
     overwritten by `err_slot`/`keep` or the `__close` callee's window, while
     keeping frame `i`'s own upvalues (`[frames[i].base .. new_top)`) open for
     its `__close` handlers.
   - `self.dropRegionActivationsFromDepth(i + 1)` drops every JIT region
     activation on discarded frames and resyncs `region_context`/`caller_context`
     to `frames[i]`.
   - Re-seat `err` and `keep` at `slot = new_top`, setting `self.depth = i + 1`
     and `self.stack_top = slot + 1 + keep.len` (only moving Zig locals across
     those non-allocating steps; no GC can run between dropping `i + 1` and
     re-seating `err`/`keep`).
3. Run `closeFrameVars(i, fpc, 0, cursor, true, slot)`.
4. Once `i` reaches `lo`, `unwindTo` / caller cleanup closes `lo`'s own upvalues
   and region activations, restores `depth`/`stack_top`, and puts `keep` back.

Caller specifics:

- **`pcall` / `xpcall` (`catchProtected`)**: `DebugHooks.onRaise` fires first on
  live frames; for `xpcall`, `handler` runs next on top of live frames (`p`);
  then `closeUnwound(p, out[0], out[0..n], true)` unwinds frame-by-frame down to
  `p`.
- **Uncaught top-level (`closeUncaught` in `exec`)**: `onRaise` ran in
  `catchExec`; `closeEscaped(0, err)` captures pre-unwind `uncaught_fault` if
  `holdsTbc`, then unwinds to `depth = 0`.
- **Host entries (`escapeHostEntry` in `capi.zig` / `hostops.zig`)**:
  `closeEscaped(entry_depth, err)` captures `uncaught_fault` (frames `[0 ..
  depth)`) if `holdsTbc`, unwinds `[entry_depth .. depth)` so outer entries'
  frames and `<close>` locals stay untouched, then runs `uncaughtToString` at
  `entry_depth`. Subsequent `renderFault` reads `uncaught_fault`, and
  `unwindTo(entry_depth, entry_top)` restores `entry_top`.
- **Coroutines (`catchInCoroutine`, `runSync`, `coroutine.close`)**: internal
  `pcall` runs first (`lo = 1`); if uncaught inside the coroutine,
  `closeUnwound(0, raw, &.{}, true)` unwinds the coroutine's stack frame-by-frame,
  sets `co.death`, and leaves the coroutine `.dead` (with `coroutine.wrap`
  re-raising in the resumer via `raiseWrapped`). `coroutine.close(co)` unwinds
  with `lo = 0, err = nil, at_fault = false`.
- **Tasks (`src/stdlib/task.lua`)**: each task runs in a coroutine driven by
  `coroutine.resume`, so task failures unwind frame-by-frame in
  `catchInCoroutine` before `idle` raises `error(e, 0)` on the main stack.
  (`Vm.startTaskDrain` currently invokes `execWith(1, null)` without
  `closeUncaught`; if `drain` ever holds `<close>`, routing it through
  `closeUncaught` covers it too.)

#### Debugger view and exception stops

- **Exception stops (`onRaise`)**: `catchExec` calls `d.onRaise` *before*
  `catchProtected` / `catchInCoroutine` / `closeUncaught` / `escapeHostEntry`,
  so an exception stop on the original fault still inspects the full pre-unwind
  stack (including all 200 frames of an overflow). An error raised *by* a
  `__close` handler (`onRaise` or `onNativeRaise` in `callClose`) is a new
  raise and sees only `[0 .. i]` plus the handler's frames, matching §5.4 of
  doc 86.
- **Stepping and stack inspection inside `__close`**: because `[i + 1 ..)` are
  dropped before `callClose`, `backtraceFrames` and `debug.traceback()` inside
  a `__close` see only `[0 .. i]` and the handler's frames (matching Lua 5.4,
  instead of dead frames above `i`). For `frames[i]` itself, when `i < orig_top
  - 1` (or `at_fault == false`) and `!f.in_flight`, rewinding `f.pc` from
  `call_pc + 1` back to `fpc` (`call_pc`, matching `catchInCoroutine`'s wrap
  adjustment) keeps `contextFrames` pointing at the `.call` line that triggered
  the overflow rather than the instruction after it.

#### Collector masks, keyframes, and replay compatibility

- **`frameShape` and `frameMask` when `frames[i]` is no longer below a `.call`**:
  Before this change, `frames[i]` (`i < orig_top - 1`) sat below frame `i + 1`,
  so `frameShape(i)` returned `.suspended_call` at `pc = call_pc + 1` with
  `limit = call.a`. Once `[i + 1 ..)` are dropped, `i == self.depth - 1` and
  `callClose` -> `callValue` sets `frames[i].in_flight = true`. Leaving `f.pc`
  at `call_pc + 1` exposes a soundness hazard: if `code[call_pc]` produced
  multret results and `code[call_pc + 1]` is a multret consumer (`.call` with
  `b == all_results`, e.g. `foo(1, deep())`), `frameMask`'s `.in_flight` arm
  reads `f.multret_top` for `code[call_pc + 1]` — which never ran and holds
  0 or a stale value — truncating the keep-mask below open `<close>` locals and
  open upvalues so `collect()` sweeps them mid-handler! Rewinding `f.pc = fpc`
  (`call_pc`) and marking `f.in_flight = true` across `closeFrameVars(i)` fixes
  both: `frameShape(i)` sees `.in_flight` at `call_pc` both before and during
  `callClose` (e.g. if `heap.internValue` collects for a non-callable handler),
  `live_in[call_pc]` keeps every live local, open upvalue, and `<close>`
  variable, `f.multret_top` is valid whenever `code[call_pc]` itself had `b ==
  all_results`, and `assertFrameShapesKnown` holds throughout. (`ret_close` has
  `callOperandsOf == null`, so `.in_flight` keeps `[0, num_registers)` whole.)
- **Keyframes cut inside `__close`**: normal-exit `closeStep` handlers run in
  a `.finish_op` continuation frame (`native_reentry_depth == 0`) with parent
  `i` below them, untouched by `closeUnwound`. Error-unwinding handlers run
  inside `callClose` -> `callValue`, which raises `native_reentry_depth` (`>= 1`,
  or `>= 2` under `host_entry`), so `canCaptureHere` is `false` and no keyframe
  is ever cut inside `closeUnwound`. `snapshot_format_version` (28) needs no
  change.
- **Replay of pre-change recordings**: saved keyframes (`version == 28`) and
  pre-change effect/history logs for runs that did not hit a depth-limited
  Lua `__close` (or inspect stack depth in `__close`) replay identically.
  Recordings of runs where a stack overflow previously skipped Lua `__close`
  handlers will now execute those handlers and diverge against the pre-change
  log (`EffectLogExhausted` / `EffectKindMismatch` / replay divergence).

#### Handler errors, handler overflow, and `parkTemp`

- **Errors inside a `__close`**: unchanged — catchable errors (including a
  second `StackOverflow` inside the handler) are caught in `callClose`, unwind
  the handler's own frames via recursive `closeUnwound(i + 1, ...)`, and replace
  `err_slot` for the outer `<close>` variables; non-catchable errors abort the
  rest.
- **Boundary at `depth == 200` and `stack_slots == 65,536`**: moving `err_slot`
  into the per-frame loop resolves overflow from deeper callees; if `frames[i]`
  *itself* is at `i == 199` or fills `65,536` slots (`fi_top == 65,536`, e.g.
  `closeRaised` after `return huge_unpack()` or 65k varargs), whether extra
  depth/register slack or a VM-rooted `err` field is reserved is settled in
  §8 (Q1, Q2).

#### Tests across tiers

- **New tests (run on tier 0, `--trace`, and `--jit-native`)**:
  - Shallow `<close>` (`pcall`, `xpcall`, uncaught, coroutine, `coroutine.wrap`,
    `coroutine.close`, `task`, host entry) whose Lua `__close` runs after
    `deep()` overflows `max_call_depth` (including traced native `deep()`).
  - Multi-frame unwind verifying close order, upvalue closing before slot
    reuse, region-activation drop (`--jit-native`), and `debug.traceback()` depth
    inside `__close` vs inside `xpcall`'s message handler.
  - Register-heavy callee exhaustion (`stack_slots`) recovering for outer Lua
    `__close`; caught `pcall(error, ...)` and `pcall(nil + 1)` loops verifying no
    traceback capture; uncaught overflow retaining full 200-frame traceback even
    when `__close` replaces the error.
  - Mid-`close` / `ret_close` overflow (`closeCursor` must not double-close).
  - GC-stress inside post-overflow `__close` at a `foo(1, deep())` call site
    (`call_pc + 1` multret consumer), plus debugger/history tests (`error_test.zig`,
    `capi_history_test.zig`) checking exception-stop stack vs handler stack.
- **Existing tests**:
  - Under Q1(a)/Q2(a,c) (no slack above 200 / 65,536): `src/capi_close_test.zig`
    (`at(197)`) and `src/interp_uncaught_test.zig` (4 overflow tests at
    `push(197, f)` and `n = 65508`) test frame `199` / slot `65,536` itself and
    keep passing untouched.
  - Under Q1(b)/Q2(b) (Lua 5.4-style depth/register slack): those 5 existing
    boundary tests pass at `197` / `65508` and move to the extended error
    ceiling.

## 7. The language server

- Completion offers `global`; semantic tokens mark it as a keyword and the
  attributes as modifiers (`readonly` for `<const>`).
- Definition of a declared global goes to its `global x` line; hover shows
  the attributes.
- Rename of a declared global renames its declaration too; across files the
  global is still one name (doc 74, "Globals across files").
- The compiler's new errors (undeclared name in a strict scope, assignment to
  a const) are diagnostics like any other, with the resolver's spans.

As built (`src/lsp/`):

- The resolver marks each occurrence `readonly` when the name cannot be
  assigned there, and records every `global x` declaration with its scope
  (`Resolution.declarations`); `declarationOf` finds the one covering an
  occurrence. `Occurrence` stays 16 bytes.
- Semantic tokens: an attribute's word has the `modifier` type; a
  `readonly` modifier marks `<const>`/`<close>` locals, `for` control
  variables, `<const>` globals and names under `global <const> *`.
- Completion offers `const` and `close` alone inside `<…>` in a `local` or
  `global` name list, read off the text so a half-typed line works. A global
  only declared is offered like an assigned one. In a strict scope
  (`Resolution.strictAt`: a `global x` in scope and no `global *`) only the
  globals declared there are offered, host ones included, since any other
  free name is an error there.
- Hover on a variable that is no library name shows its declaration as
  code (`local N <const> = 10`, the folded constant included), and notes
  that a `for` control variable is read-only.

## 8. Open questions for review

Q1–Q4 became D5–D8 (2026-11-01); the `global a, b = …` evaluation order and
frozen-table `__newindex` behavior are resolved. Three open questions remain
for §6.5 (frame-by-frame `__close` unwind):

1. **Q1 — Depth headroom at `max_call_depth` (`200`) when frame `199` itself
   closes.** Dropping `[i + 1 ..)` frees frames for `i <= 198`, but if frame
   `199` (at `depth == 200`) already opened a `<close>` local and then calls past
   the limit or reaches `close`/`ret_close`, `[200 .. 200)` is empty and no
   frame is freed:
   - **(a) Keep `max_call_depth = 200` hard:** frame `199` fails pushing a Lua
     `__close` with `"stack overflow"` (native `__close`s in the same scope
     still get that error). Preserves all 5 existing overflow tests in
     `capi_close_test.zig` (`at(197)`) and `interp_uncaught_test.zig`
     (`push(197, f)`).
   - **(b) Lua 5.4-style error depth slack:** cap normal execution at
     `max_call_depth = 200` and size `Vm.frames` with extra slots (like 5.4's
     `LUAI_MAXCCALLS / 10 * 11`, +20 frames) for `closeUnwound` and `xpcall`'s
     message handler, so even depth-200 scopes run Lua `__close` handlers.
     (Changes those 5 boundary tests to test the slack ceiling instead.)

2. **Q2 — `parkTemp` / register-file headroom when frame `i` itself fills
   `stack_slots` (`65,536`).** Moving `closeUnwound`'s `err_slot` / `keep`
   reservation after dropping `[i + 1 ..)` fixes deeper-callee register
   exhaustion, but if frame `i` itself ends at `65,536` (65k varargs or
   `closeRaised` after `ret_close` of an oversized multret), `parkTemp` still
   has no slot:
   - **(a) Root `err` in a `Vm` field** (like `pending_error` in
     `forEachRootHeader`, leaving `xpcall`'s `keep` slice on stack):
     `closeUnwound` and `closeRaised` never fail on `parkTemp(err)` so native
     `__close`s always run even at 65,536/65,536, while Lua `__close`s still
     require `fi_top + handler.nreg <= 65,536` (preserving
     `interp_uncaught_test.zig`'s varargs test at `n = 65508`).
   - **(b) Reserve `EXTRA_STACK` above the normal push ceiling** inside
     `stack_slots` (normal pushes stop below `65,536 - extra`, leaving `parkTemp`
     + small Lua `__close` windows room at `n = 65508` — changing that test's
     cutoff).
   - **(c) Keep `parkTemp` on `stack_slots` unchanged** and only move
     `closeUnwound`'s slot check below the frame-drop step.

3. **Q3 — Split `synthErrorText` off from `describeFault`'s traceback walk in the
   same change?** Splitting message synthesis from `backtraceFrames` makes bare
   faults (`nil + 1`, `StackOverflow`) caught by `pcall` skip building and
   discarding `[]FaultFrame` too (recommended cleanly alongside `uncaught_fault`),
   rather than keeping `synthErrorText` calling `describeFault`.

## References

- Lua 5.5 reference manual §3.3.5 (`for`: read-only control variables, the
  closing value), §3.3.7 (global declarations), §3.3.8 (to-be-closed
  variables), §8.1 (`global` reserved, `LUA_COMPAT_GLOBAL`):
  https://www.lua.org/manual/5.5/manual.html
- Luau library, `table.freeze` / `table.isfrozen` / `table.clone`:
  https://luau.org/library; source `VM/src/ltablib.cpp` (`tfreeze`, `tclone`).
- Doc 74 §6.3 (the resolver owns scoping), "Globals across files".
- Doc 62 (global slot hints), doc 68 (`pcall` frames), doc 73 (coroutines),
  doc 14 (grids), doc 47 (`ArrayPart.frozen`), doc 04 (snapshot schema).
- TODO.md, "Language: declaring a global" (superseded by this doc).
