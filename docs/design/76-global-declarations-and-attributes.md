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
- [x] **D9 — error-handling depth slack (`200 + 20`)** (§6.5): decided
  2026-12-24 — ordinary code and normal scope exits (`477cfbd5`) stay at
  `max_call_depth = 200`; `closeUnwound` and `xpcall`'s message handler (both
  `catchProtected` and `protectedCallSync`) may grow to `220`.
- [x] **D10 — error-handling register reserve (`65,536 + 512`)** (§6.5):
  decided 2026-12-24 — stacks allocate `66,048` slots (`% 64 == 0`), normal
  code caps at `65,536`, and only error unwinding raises `reg_limit`.
- [x] **D11 — split `synthErrorText` off first** (§6.5): decided
  2026-12-24 — own first commit removing the wasted `backtraceFrames`
  walk from caught bare faults, pinned by allocation count (at depth > 28).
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
  - [x] frame-by-frame unwind in `Vm.closeUnwound`, so Lua `__close`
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

#### Decisions (D9–D11, 2026-12-24)

- **D9 — Error-handling depth slack (Q1):** ordinary code and normal scope
  exits (`close` / `ret_close` in `closeStep` and `closeRaised`, commit
  `477cfbd5`) keep `max_call_depth = 200`. While unwinding an error
  (`closeUnwound`, and `xpcall`'s message handler in both `catchProtected` and
  `protectedCallSync`), calls may grow up to `max_call_depth +
  error_depth_slack` (`200 + 20 = 220`). An overflow inside the slack is that
  handler's own error, caught by `callClose` (or `"error in error handling"`
  for `xpcall`) and passed to the remaining handlers.
- **D10 — Error-handling register reserve above `65,536` (Q2):** ordinary code
  caps at `stack_slots = 65,536` (`n = 65,508` threshold unchanged). Both the
  main stack and coroutine `Stack`s allocate `total_stack_slots = stack_slots
  + error_stack_slack` (`65,536 + 512 = 66,048`, a multiple of 64 for
  `gc_keep` and `tagMask`'s 64-byte SIMD blocks). Error unwinding raises the
  active register bound to `error_reg_limit = total_stack_slots - 1` (`66,047`):
  leaving the last slot (`total_stack_slots - 1`) unreservable by callee frames
  guarantees `slot + 1 <= total_stack_slots` holds for every frame (normal or
  slack), so `closeUnwound` can always seat the single error value without
  overflowing the slab or a separate VM-rooted error field.
- **D11 — Split `synthErrorText` off first (Q3):** split bare-fault message
  synthesis from `describeFault`'s `backtraceFrames` walk as its own commit
  before D9/D10/unwind, pinned by an allocation-count assertion at depth > 28
  (Rule #22; `MsgScratch.buf` is 2,048 B and `FaultFrame` is 72 B, so 28 or
  fewer frames fit on the stack without hitting `gpa`).

#### Where `TODO.md`'s proposal needs correction

1. **A Lua handler runs at depth `fi + 2`, not `fi`'s depth.** Dropping frames
   `[fi + 1 .. depth)` leaves `frames[fi]` at index `fi` (depth `fi + 1`), so
   `callClose` (`callValue`) pushes the `__close` frame at `fi + 1` (depth
   `fi + 2`). Whenever `fi == max_call_depth - 1` (`199`, depth `200`) — e.g.
   frame `199` already held an open `<close>` and called a function that tripped
   `depth >= max_call_depth` — `[200 .. 200)` is empty and drops nothing.
   Recovering `fi == 199` requires D9's depth slack (`200 + 20`), whereas
   shallower callers (`fi <= 198`, such as `pcall(function() local o <close> = v
   deep() end)`) drop `deep()`'s frames and stay within `200`.
2. **Tracebacks are only captured for uncaught escapes, and only after
   `xpcall`.** Capturing a backtrace unconditionally before `closeUnwound` would
   violate zero-overhead caught errors and would miss `xpcall`'s ordering
   (`xpcall`'s message handler runs *before* frames drop).
3. **Register-file exhaustion in callers vs in `fi` itself.** Dropping frames
   above `fi` reclaims their register windows first; if `fi` itself filled all
   `65,536` slots (65k varargs or a `ret_close` multret span), only D10's
   register reserve gives `err_slot` and Lua `__close` room.
4. **`capi_close_test.zig`'s test closes normally at depth 200.** `at(197)`
   reaches `ret_close` at depth 200 (not an error unwind from `deep()`), so under
   D9 (`closeStep` keeps `477cfbd5`'s limit `200`) that test — and the 4 tests
   in `interp_uncaught_test.zig` — keep today's behavior unchanged (see "Tests
   across tiers" below for the 5 tests vs new error-unwind tests).

#### Depth slack & register reserve mechanics, storage, and traces

- **Slab layout soundness above `65,536` (`total_stack_slots = 66,048`):**
  every stack slot index in runtime state and wire schemas is already wider
  than `u16`: `CallFrame.base`, `varargs_base`, `Vm.stack_top`, `Vm.reg_top`,
  `OpenUpvalue.index`, and `open_upvalue_ceiling` are `usize`; `FinalCut`'s
  `result_base` is `u32`; `trace_ir.RoomAux.extent` is `u23`; and
  `schema/trace.json` stores `FrameRef.base`, `varargs_base`,
  `OpenUpvalueRef.stack_index`, `Thread.ret_lo`, and `yield_lo` as `uint32`.
  Register offsets *within* a frame (`ret_dest`, bytecode operands,
  `IrInstr.a`/`b`) remain `u16`, while `FrameResult` (`packed struct(u64)
  { reg: u32, count: u32 }`), `capi.ChainResult` (`{ status: u64, frame_result:
  u64 }`), `src/asm/hostcall_x64.S`, `CallFrame.close_span: u32`, and
  `opRet`/`opRetCloseSlow`/`closeStep`/`pushMetaFrame`/`opRetFinish`/`finishOp`
  are widened to `u32` so returns of `>= 65,536` values inside error slack do
  not wrap in ReleaseFast or panic in Debug (`CallFrame.ret_count: u16` keeps
  `all_results = 65,535` for call wiring, `CF_SIZE = 88` is unchanged using
  existing tail padding, and `.finish_op` keyframes still only cut outside
  error slack where `close_span <= 65,535` fits `FrameRef.ret_count: u16`).
  `catchProtected` caps `xpcall`'s caller scratch output at `self.regCapacity()`
  rather than `total_stack_slots`, agreeing with `protectedCallSync` and
  `callNative`. Sizing `Vm.gc_keep` (`total_stack_slots / 64` = 1,032 `u64`
  words) and `coroutine.Stack` (`boundary_scratch`, `payloads`, `tags` at
  `66,048`, aligned by `stack_mem.block_align`, plus
  `frames: *[max_error_call_depth]CallFrame` = `220` entries per stack) keeps
  `tagMask`'s `@Vector(64, u8)` aligned and in bounds.
- **Memory cost per stack (`src/coroutine.zig:55–60`, `CF_SIZE = 88`,
  `Value = 16 B`):**

  | Region | Before (`65,536` / `200`) | After (`66,048` / `220`) | Raw delta | 4 KiB-page align | 16 KiB-page align |
  | --- | ---: | ---: | ---: | ---: | ---: |
  | `boundary_scratch` | 1,048,576 B | 1,056,768 B | +8,192 B | +8 KiB | +16 KiB |
  | `payloads` | 524,288 B | 528,384 B | +4,096 B | +4 KiB | +16 KiB |
  | `tags` | 65,536 B | 66,048 B | +512 B | +4 KiB | +16 KiB |
  | `frames` | 17,600 B | 19,360 B | +1,760 B | +0 B | +0 B |
  | **Total per `Stack`** | **1,656,000 B** | **1,670,560 B** | **+14,560 B** | **+16 KiB** (+0.99%) | **+48 KiB** (+2.9%) |

  On demand-paged OSes, `Stack.gc_units` (`committedFloor(block_size, 4)`)
  stays unchanged; `stack_pool` (`cap = 16`) holds at most +256 KiB virtual on
  4 KiB-page hosts (+768 KiB on 16 KiB-page hosts). On wasm32 (`region_align =
  16`, eagerly committed linear memory), each coroutine commits +14,560 B and
  `gc_units` increases automatically. `Vm.gc_keep` grows from `1,024` to
  `1,032` `u64` words (+64 B per VM), and adding `depth_limit: u32` +
  `reg_limit: usize` adds up to 16 B aligned per `Vm` and `Thread.saved`.
- **Every "is there room" check reads the current limit, never the storage
  length:** split across the tree (including asm):

  *Current limit (reads `depth_limit` / `reg_limit` (`66,047` in slack), or
  `stack_slots` / `max_call_depth` where the normal cap is deliberate):*
  - `src/interp.zig:2070` (`regCapacity`) — returns `self.reg_limit`; `depthLimit`
    returns `self.depth_limit`.
  - `src/interp.zig:3810` (`pushFrameVararg`) — check `self.depthLimit()`.
  - `src/interp.zig:3850` (`pushFrameImage`) — assert `self.depth < self.depthLimit()`
    (otherwise the debug assert fires at depth 200 inside error slack).
  - `src/interp.zig:3900` (`bindAndPushClosure`, which `pushMetaFrame` at
    `15514` calls) — check `self.depthLimit()`.
  - `src/interp.zig:14187` (`enterCallee`) — check `self.depthLimit()`.
  - `src/interp.zig:5572` (`writeAcross`, used by `resumeInto:5596` and
    `returnToResumer:5642`) — check `to.reg_limit`, **not** `to.tags.len`, so
    an `all_results` resume/yield/return cannot write into a non-unwinding
    stack's reserve.
  - `src/interp.zig:5611` (`startInto`) — check `co.saved.reg_limit` (matches
    `stack_slots` for a fresh coroutine, keeps the rule uniform).
  - `src/asm/hostcall_x64.S:194` — compare against `VM(VM_REG_LIMIT)(%rdi)`,
    **not** `VM(VM_PAYLOADS + SLICE_LEN)(%rdi)` (which becomes `66,048` and
    breaks `capi_hostcall_test.zig:1346–1370`). Export `VM_REG_LIMIT` (and its
    width check) in `src/asm/offsets_x64.zig`, and regenerate
    `src/asm/offsets_x64.inc` because `depth_limit`/`reg_limit` in `Vm` and
    `SavedContext` (`Vm.main_saved`) shift `VM_DEPTH`, `VM_FRAMES`, `VM_TAGS`,
    and `VM_PAYLOADS`.
  - `src/asm/hostcall_x64.S:151` — keeps `cmpl $MAX_CALL_DEPTH, VM(VM_DEPTH)(%rdi)`
    (`200`), falling back to `mahina_hostcall_slow` -> `pushHostCall` ->
    `bindAndPushClosure`, which checks `self.depthLimit()`.
  - `src/keyframeser.zig:1037, 1041` (`restoreContext`) — `1037` already reads
    `vm.regCapacity()` (`65,536`); change `1041` from `vm.frames.len` (`220`)
    to `vm.depthLimit()` (`200`) so the pre-check matches `pushFrameVararg:1104`.
  - `src/interp.zig:1746, 2890, 2926, 3820, 3851, 3911, 3931, 4297, 4367,
    4426, 4572, 5218, 5475, 14188, 14545, 14546, 14576, 14690, 14723, 15032`
    and `src/stdlib/table.zig:236`, `src/stdlib/string.zig:577` — all already
    read `regCapacity()` (`self.reg_limit`).
  - `src/interp.zig` `roomAt` (`2078`), `seedTraceInputs` (`2125`),
    `prepareNativeEpisode` (`2528`), `findGlueHere`, `maybeArmGlueWithSrc`, and
    `tryRunGlueNative` — deliberately cap at `max_call_depth` (`200`) and
    `stack_slots` (`65,536`) for traces (`irinterp.zig:1133`,
    `nativegen.zig:1754–1768, 3964, 4054`,
    `nativegen_emit.zig:1243–1250, 1770–1785`).
  - `src/trace_recorder.zig:10065, 10121` (`table.unpack` recording) — keep
    `regwindow.stack_slots` (`65,536`). Inside an error `__close` or `xpcall`
    handler, `table.unpack` (`src/stdlib/table.zig:236`) and `string.codepoint`
    (`src/stdlib/string.zig:577`) read `vm.regCapacity()`, so a guest inside an
    unwinding handler sees `66,047` rather than `65,536`; a trace guarded at
    `65,536` simply declines/side-exits to tier 0, so **what a guest sees
    inside a handler is identical on tier 0, `--trace`, and `--jit-native`**.

  *Storage size (correctly sized to `total_stack_slots` / `max_error_call_depth`,
  or unrelated budget):*
  - `src/coroutine.zig:53, 57–60, 99–101, 241` (`Stack` and `SavedContext`) —
    `total_stack_slots` / `max_error_call_depth`.
  - `src/interp.zig:1190, 1923` (`Vm.frames`, `Vm.gc_keep`) —
    `max_error_call_depth` / `total_stack_slots / 64`.
  - `src/interp.zig:10623, 10692` (`findGlueHere`, `maybeArmGlueWithSrc`) —
    use `stack_slots` (`65,536`) so glues stay uniformly capped below the error
    reserve on both tier 1a and native; backing lanes are `total_stack_slots`.
  - `src/interp.zig:4965–5043` (`fillKeep`, `tagMask`, `forEachKeptRegister`,
    `scrubDeadRegisters`) and `src/keyframeser.zig:472, 1148` — `total_stack_slots`
    is a multiple of 64.
  - `src/nativegen_emit.zig:1321, 1463, 1523, 1585, 1603, 1679, 1879` — index
    `frames[depth - 1]` (or walk down `pop_count`), never compare against the
    array length; bounded by `max_error_call_depth` (`220`) and gated by the
    `200` walls.
  - `src/trace_snapshot.zig:293` (`Budget.max_slots = 65536`) — unrelated
    per-candidate snapshot admission budget.
  - `src/interp.zig:5614` (`co.saved.boundary_scratch[0 .. lead + args.n]`) —
    bounded by `startInto`'s `co.saved.reg_limit` check at `5611`.

- **Per-stack limits & restoration on every exit:** `Vm` and `SavedContext`
  hold `depth_limit: u32` (default `max_call_depth = 200`) and `reg_limit:
  usize` (default `stack_slots = 65,536`). Storing the limits in `SavedContext`
  means a coroutine resumed *inside* an error `__close` (`coroutine.resume(co)`)
  switches onto `co`'s own `200` / `65,536` limits and restores the outer
  stack's `220` / `66,047` on return or yield. Within a stack, one shared
  helper (`enterErrorLimits`, returning a guard with `restore` called via
  `defer`) raises `(depth_limit, reg_limit)` to `(max_error_call_depth,
  error_reg_limit)` (`220`, `66,047`) around exactly three sites: `closeUnwound`,
  `catchProtected`'s `xpcall` handler call, and `protectedCallSync`'s `xpcall`
  handler call (`src/interp.zig:4653–4665`):
  - *Normal return of `__close` / nested `closeUnwound`:* `defer` restores
    `prev_*` (idempotent across nested `callClose` unwinds; `prev_*` is
    already `220`/`66,047` inside nested `callClose` and `200`/`65,536` at the
    outermost unwind).
  - *Overflow inside the slack (`depth == 220` or `base + nreg > 66,047`):*
    `callValue` returns `Error.StackOverflow`, which is catchable; `callClose`
    catches it, runs `closeUnwound` for anything `__close` itself opened, and
    returns `"stack overflow"` to replace `err_slot` for remaining handlers;
    `xpcall`'s handler turns it into `"error in error handling"`.
  - *Yield or refused yield inside `__close`:* `callClose` and `xpcall`'s
    handler run inside `callValue` (`native_reentry_depth >= 1`), so
    `canYield()` refuses `coroutine.yield` with a catchable error; `callClose`
    catches it cleanly and `defer` restores limits on unwind. (And resuming
    another coroutine inside `__close` swaps `SavedContext`, so `co` cannot see
    slack, and `writeAcross` checks `to.reg_limit`.)
  - *`os.exit` / `OutOfMemory` / `Interrupted` / `DebugTerminated` / fatal
    errors (`!catchable(e)`):* Zig `defer` runs on every error-return edge out
    of `closeUnwound`, `catchProtected`, and `protectedCallSync`, restoring
    `depth_limit` and `reg_limit` to `200` and `65,536` before the error
    reaches the caller. `unwindTo(0, 0)` and `abandonRun()` assert `200` /
    `65,536`.
  - *Normal-exit `<close>` (`closeStep`, `closeRaised`, commit `477cfbd5`):*
    neither enters `closeUnwound` while pushing `__close` or running sibling
    vars in `closeRaised` (`closeFrameVars(..., unwinding = false)`), and
    `callClose` itself does *not* raise limits — so a normal-exit `close` /
    `ret_close` at `200` / `65,536` still overflows cleanly per `477cfbd5`.
    (If that `Error.LuaError` then unwinds out of the block into an outer
    frame's `<close>`, `closeUnwound` *does* run the outer `<close>` with
    slack.)
- **Traces (`guard_room`, inline pushes, glues) keep comparing against `200`
  and `65,536`:**
  - `roomAt(base)` and `prepareNativeEpisode` (`ctx.reg_capacity`) stay capped
    at `max_call_depth` (`200`) and `stack_slots` (`65,536`), while emitted
    native pushes (`nativegen_emit.zig`), glues (`nativegen_emit.zig`,
    `interp.zig`), and `guard_room` (`irinterp.zig`, `nativegen.zig`) keep
    their immediate `MAX_CALL_DEPTH = 200` check.
  - *Why output is identical on all tiers (tier 0, `--trace`, `--jit-native`):*
    up to `200` / `65,536`, traces execute identically to tier 0 and exit to
    tier 0 before any push/glue that would cross `200` / `65,536`. Inside error
    slack (`depth >= 200` or slots `>= 65,536`), `guard_room`, native inline
    pushes, and glue entry checks decline immediately to tier 0 before mutating
    frames or registers, and tier 0 enforces `220` / `66,048` identically for
    every tier.
  - *Why early exit cannot loop:*
    1. A loop trace's `guard_room` is hoisted to the **preheader**
       (`trace_ir.zig`); failing it takes a `completed == 0` entry exit at the
       anchor before iteration 0, so tier 0 runs that iteration (crossing `200`
       via `220` slack), advances the loop state, and `completed == 0` ratchets
       the head penalty so the loop does not bounce endlessly. `guard_room` is
       never a side-trace anchor.
    2. Non-hoisted `guard_room` and native inline pushes (`nativegen_emit.zig`)
       check limits *before* committing the push or clearing
       `sibling_hop_taken`; tier 0 executes the call at the post-exit PC and
       advances past it (or overflows at `220` / `66,048`).
    3. Committed-exit glue checks (`nativegen_emit.zig`, `tryRunGlueNative`)
       run after the loop's final iteration already flushed to `post_pc` and
       decline *before* frame motion, so tier 0 resumes at `post_pc` without
       re-running the finished iteration.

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
  and throws `.frames` away; D11 splits `describeFault` into message synthesis
  (no `backtraceFrames` walk) and full fault reporting so bare faults caught in
  a `pcall` loop skip the allocation too, while `error(msg)` in a `pcall` loop
  keeps zero traceback allocation and identical cost.
- **Traceback slice (`[]FaultFrame` + leaf site) — single owner and lifetime:**
  captured **only** in `closeEscaped(..., capture = true)` (called by
  `closeUncaught` for top-level chunks and `escapeHostEntry` for C-API /
  host-op entries), and **only** when `catchable(err)` and
  `holdsTbc(self.frames[entry_depth..self.depth])` are both true. Before
  `closeUnwound` drops any frame, it stores the pre-unwind leaf metadata
  (`chunk`, `proto_id`, `line`, `start`, `end`, `self_located`, original fault
  message) and `backtraceFrames(gpa, .running)` into `Vm.uncaught_fault`.
  Caught errors (`pcall`/`xpcall`), `coroutine.close`, dying coroutines
  (`catchInCoroutine`, `runSync` — which publish only `co.death`), and uncaught
  errors without `<close>` variables pay **zero** capture cost.

  *One owner at a time (why not clear in `unwindTo` or every entry):*
  - **`uncaughtToString` (`src/interp.zig:3125`)** is a protected `__tostring`
    call on an already-escaping error, not a new escaping entry. It calls
    `closeEscaped(entry_depth, e, false)` (never capturing), so a `__tostring`
    that opens a `<close>` local and raises can neither overwrite the outer
    fault's `uncaught_fault` in `escapeHostEntry` nor populate it mid-`describeFault`.
    And because `unwindTo` itself never touches `uncaught_fault`, the internal
    `unwindTo` calls in `uncaughtToString:3127` and `callClose:4553` cannot wipe
    an active escape's traceback.
  - **Host entries (`capi.guestFault` at `src/capi.zig:655` and `hostops.settle`
    at `src/hostops.zig:421`)** own their capture for the duration of that Zig
    frame via a single save/restore pair:
    `const prev_fault = vm.swapUncaughtFault(null); defer vm.restoreUncaughtFault(prev_fault);`.
    Every exit edge — normal `renderFault`, `sink == null`, a C callback that
    swallows the error, a nested host entry failing inside a `__close` handler,
    or `DebugRewind` — frees this entry's captured fault and restores the outer
    one. A nested entry can neither overwrite an outer fault nor leak a stale
    traceback into a later unrelated error.
  - **Top-level `Vm.exec` escapes (`closeUncaught`)** return the error before
    the caller invokes `describeFault`, so `Vm` owns that single slot until the
    next `beginTopLevelEpoch` (covering `repl.zig:574, 586`, which calls
    `unwindTo` instead of `abandonRun`), `abandonRun`, `closeUncaught`, or
    `Vm.deinit`.
  - **`describeFault`** snapshots/reads `self.uncaught_fault` *before* calling
    `renderUncaughtError`, renders `self.pending_error` (preserving §6.2: a
    `__close` that raises replaces the message while keeping the original
    fault's traceback), and **dupes** `uncaught_fault.frames` (and any
    `uncaught_fault`-owned `message` bytes) into `arena` — never returning a
    slice borrowing VM-owned memory. Because `closeEscaped` has already unwound
    `[entry_depth .. depth)`, `uncaughtToString` runs any error object's
    `__tostring` at `entry_depth` instead of failing with a second
    `StackOverflow`.

- **All `describeFault` callers and `frames` ownership:**

  | Caller | `arena` passed | Who owns & frees `fault.frames` |
  | --- | --- | --- |
  | `src/main.zig:959` | `fault_arena` | `fault_arena.deinit()` |
  | `src/repl.zig:580` | `arena` | `arena.deinit()` |
  | `src/capi.zig:706` | `arena` | `arena.deinit()` |
  | `src/hostops.zig:423` (`FaultSink` -> `capi.zig:557`) | sink's arena | sink |
  | `src/dap/adapter.zig:623` | `arena` | `arena.deinit()` |
  | `src/wasm_entry.zig:589, 856` | `gpa` | `gpa.free(fault.frames)` at `596, 866` (`fault.message` handed to `res.diag`, freed by `mahina_free_result`) |
  | `src/interp.zig:4725` (`synthErrorText`) | `MsgScratch` | split away in D11 (no longer calls `describeFault`) |
  | Tests (`interp_testutil.zig:213`, `interp_bytecode_test.zig`, `interp_effects_test.zig`, `interp_aio_test.zig`) | test `arena` | `arena.deinit()` |

#### Order of unwinding across all paths

Inside `closeUnwound(lo, err, keep, at_fault)` (after `defer`-raising limits to
`220` / `66,048`, `i` descending from `orig_top - 1` down to `lo`), before
`closeFrameVars(i, ...)` runs on any frame `i` that holds `tbc_vars`:

1. Read `fpc = if ((at_fault and i == orig_top - 1) or f.in_flight) f.pc else f.pc -| 1`
   and **`cursor = self.closeCursor(i, self.depth)` before dropping frame
   `i + 1`**. (`closeCursor` checks `frames[i + 1].ctl.cont == .finish_op` to
   skip the variable already closing in `closeStep`; dropping `i + 1` first
   would make `closeCursor` return `null` and run that `__close` a second time.)
2. Drop `[i + 1 .. self.depth)`:
   - `new_top = frames[i].base + frames[i].closure.proto.num_registers` (never
     dropping `frames[i]`'s own `varargs`, which reside below `frames[i].base`).
     Any pending `ret_close` multret values above `new_top` are discarded since
     unwinding never executes `ret`.
   - `self.closeUpvaluesFrom(new_top)` closes and detaches every open upvalue
     belonging to discarded frames `[i + 1 ..)` *before* their stack slots are
     overwritten by `err_slot`/`keep` or the `__close` callee's window, while
     keeping frame `i`'s own upvalues (`[frames[i].base .. new_top)`) open for
     its `__close` handlers.
   - `self.dropRegionActivationsFromDepth(i + 1)` drops every JIT region
     activation on discarded frames and resyncs `region_context`/`caller_context`
     to `frames[i]`.
   - Rewind `frames[i].pc = fpc` (when `!f.in_flight` and `(i < orig_top - 1 or
     !at_fault)`) and mark `frames[i].in_flight = true`.
   - Assert `slot + 1 <= self.tags.len` (always holds because every pushed
     frame has `slot <= error_reg_limit == total_stack_slots - 1`). Separately,
     if `slot + 1 + keep_len > self.tags.len` (e.g., an `xpcall` native handler
     returning `> 512` values above a 65k-vararg frame), drop `keep`
     (`keep_len = 0`), turn `Error.StackOverflow` into the current error (located
     at frame `i` after rewinding `depth`/`pc`), and continue running frame `i`'s
     `<close>` and all lower frames. Thus `closeUnwound` **never** returns a
     catchable error; for a frame pushed right at `slot == 66,047`, `stack_top`
     is `66,048` (`reg_limit + 1`), so `callClose` catches `StackOverflow` cleanly
     and passes it down to lower handlers.
   - Re-seat `err` and `keep[0..keep_len]` at `slot = new_top`, setting
     `self.depth = i + 1` and `self.stack_top = slot + 1 + keep_len` (moving
     only Zig locals across non-allocating steps, or seating `nil` before
     `synthErrorValue(Error.StackOverflow)` allocates so GC sees no garbage).
3. Run `closeFrameVars(i, fpc, 0, cursor, true, slot)`.
4. Once `i` reaches `lo`, caller cleanup (`unwindTo`, `catchProtected`,
   `closeEscaped`, `leaveRunning`) closes `lo`'s own upvalues and region
   activations and restores `depth`/`stack_top` and `keep`.

Caller specifics (and `startTaskDrain`):

- **`pcall` / `xpcall` (`catchProtected`, `protectedCallSync`)**:
  `DebugHooks.onRaise` fires first on live frames; for `xpcall`, both
  `catchProtected` and `protectedCallSync` (`src/interp.zig:4653–4665`) raise
  limits via the shared `enterErrorLimits` `defer` helper and run `handler` on
  top of live frames (`catchProtected` caps `out` to caller's `self.regCapacity()`);
  then `closeUnwound` unwinds frame-by-frame down to `p` (or `entry_depth`).
  Because `closeUnwound` converts `keep` overflow into a handler-like error and
  never fails with a catchable error, only non-catchable faults (`Interrupted`,
  `OutOfMemory`, `DebugRewind`, `Exit`, etc.) propagate from `closeUnwound` and
  do so immediately with the frames still live (`describeFault` names the
  handler). No early discard or `catchExec`/`catchInCoroutine` retry loops are
  needed.
- **Uncaught top-level (`closeUncaught` in `exec`)**: `onRaise` ran in
  `catchExec`; `closeEscaped(0, err, true)` captures pre-unwind
  `uncaught_fault` if `holdsTbc`, then unwinds to `depth = 0`.
- **Host entries (`escapeHostEntry` in `capi.zig:655` / `hostops.zig:421`)**:
  the caller brackets the escape with `swapUncaughtFault(null)` /
  `defer restoreUncaughtFault(prev_fault)`. `closeEscaped(entry_depth, err, true)`
  captures `uncaught_fault` (frames `[0 .. depth)`) if `holdsTbc`, unwinds
  `[entry_depth .. depth)` so outer entries' frames and `<close>` locals stay
  untouched, then runs `uncaughtToString` at `entry_depth` (which passes
  `capture = false` on any internal fault). Subsequent `renderFault` /
  `sink.fault` reads `uncaught_fault`, `unwindTo(entry_depth, entry_top)`
  restores `entry_top`, and `defer` frees this entry's fault and restores any
  outer one.
- **Coroutines (`catchInCoroutine`, `runSync`, `coroutine.close`)**: internal
  `pcall` runs first (`lo = 1`); if uncaught inside the coroutine,
  `closeUnwound(0, raw, &.{}, true)` unwinds the coroutine's stack frame-by-frame,
  sets `co.death`, and leaves the coroutine `.dead` (with `coroutine.wrap`
  re-raising in the resumer via `raiseWrapped`). `coroutine.close(co)` unwinds
  with `lo = 0, err = nil, at_fault = false`.
- **Tasks (`src/stdlib/task.lua`, `startTaskDrain`)**: each task runs in its
  own coroutine via `coroutine.resume(t.co)` (`task.lua`'s `step`), so failing
  tasks unwind via `catchInCoroutine` before `idle` raises `error(e, 0)` on the
  main stack. At `startTaskDrain` (`src/interp.zig`), the main chunk has
  already returned (`depth == 0`, so all top-level `<close>` locals are already
  closed) and `task.lua`'s own `drain`/`tick`/`idle`/`runReady`/`step` declare
  zero `<close>` variables, so **no pending `<close>` can currently be skipped
  by `startTaskDrain` omitting `closeUncaught`**. Even so, wrapping
  `startTaskDrain`'s `execWith` in `catch |err| return self.closeUncaught(err)`
  matches the resumed-drain path in `exec` and keeps the invariant uniform if
  `task.lua` ever uses `<close>`.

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
  instead of dead frames above `i`). Rewinding `frames[i].pc` from `call_pc + 1`
  to `fpc` (`call_pc`, matching `catchInCoroutine`'s wrap adjustment) keeps
  `contextFrames` pointing at the `.call` line that triggered the overflow
  rather than the instruction after it.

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

#### Planned commit breakdown and tests per commit

Each commit builds cleanly and passes `just test` plus its focused tests before moving on:

1. **`perf(vm): split fault message synthesis from backtrace walk` (D11)**
   - Split `Vm.describeFault` into message/location synthesis (`faultSummary`)
     and full `describeFault` (`backtraceFrames`); route `synthErrorText`
     (`synthErrorValue` / `faultText`) through the backtrace-free path.
   - *Tests*: allocation-count test (using `mem.TrackingAllocator`, no
     wall-clock timers per Rule #22) at **depth > 28** (e.g., depth 5 vs depth
     150, because `MsgScratch.buf` is 2,048 B and `FaultFrame` is 72 B, so 28 or
     fewer frames fit on the stack with zero `gpa` allocations even before D11)
     showing `pcall(function() return nil + 1 end)` and `pcall(error, "x")`
     perform constant allocations independent of call depth (zero
     `[]FaultFrame` allocation); existing `describeFault` tests in
     `interp_bytecode_test.zig` pass unchanged.
2. **`feat(vm): add error-unwind depth slack and register-file reserve` (D9, D10)**
   - Add `error_depth_slack = 20` (`max_error_call_depth = 220`),
     `error_stack_slack = 512` (`total_stack_slots = 66,048`), and
     `error_reg_limit = total_stack_slots - 1` (`66,047`) to `Vm`, `gc_keep`,
     and `coroutine.Stack`; widen `FrameResult`, `capi.ChainResult`,
     `src/asm/hostcall_x64.S`, `CallFrame.close_span`, and
     `opRet`/`opRetCloseSlow`/`closeStep`/`pushMetaFrame`/`opRetFinish`/`finishOp`
     to `u32` (bridging `.finish_op` through `FrameRef.ret_count: u16`);
     cap `catchProtected` `out` at `self.regCapacity()`; add per-stack
     `depth_limit`/`reg_limit` in `Vm` and `coroutine.SavedContext`; switch
     `pushFrameVararg`, `pushFrameImage`, `bindAndPushClosure`, `enterCallee`,
     `writeAcross` (`to.reg_limit`), `startInto` (`co.saved.reg_limit`), and
     `keyframeser.zig:1041` (`vm.depthLimit()`) to the current limit; export
     `VM_REG_LIMIT` in `src/asm/offsets_x64.zig`, update
     `src/asm/hostcall_x64.S:194`, and update `src/asm/offsets_x64.inc`; keep
     `roomAt` and `ctx.reg_capacity` at `200` / `65,536` for traces; add the
     shared `enterErrorLimits` helper around `closeUnwound`, `catchProtected`'s
     `xpcall` handler, and `protectedCallSync`'s `xpcall` handler (leaving
     `closeStep` and `closeRaised` at normal `200` / `65,536` per `477cfbd5`).
   - *Tests*: `xpcall` message handler runs at depth `200` (both bytecode
     `catchProtected` and Zig `protectedCallSync`) and overflows cleanly into
     `"error in error handling"` at `200 + slack`; `mahina_hostcall_entry` near
     `65,536` (existing `capi_hostcall_test.zig:1346–1370` stays green);
     coroutine resumed inside an error `__close` keeps normal limit `200` and
     `all_results` resume/yield near `65,536` refuses writes past `65,536`
     (`writeAcross`); `os.exit`, refused yield, and fatal errors inside slack
     restore `vm.depth_limit == max_call_depth` and `vm.reg_limit ==
     stack_slots` (asserted directly, not only via a later overflow); loop
     trace inside error slack exits `guard_room` to tier 0 without looping and
     produces identical output on tier 0, `--trace`, and `--jit-native`; the 5
     existing `477cfbd5` normal-close tests stay green (note below).
3. **`fix(vm): capture uncaught fault traceback lazily before closeUnwound unwinds`**
   - Add VM-owned `uncaught_fault` cache captured in `Vm.closeEscaped(...,
     capture = true)` using `faultLeafSite(err)` (faulting instruction site
     for bare runtime faults, `callSiteAt(1)` for `LuaError`) only when
     `catchable(err)` and `holdsTbc(...)` hold; pass
     `capture = false` from `uncaughtToString`; add `swapUncaughtFault` /
     `restoreUncaughtFault` around `capi.guestFault` and `hostops.settle`;
     clear in `beginTopLevelEpoch`, `abandonRun`, `closeUncaught`, and
     `Vm.deinit`; update `describeFault` to read `uncaught_fault` *before*
     `renderUncaughtError` and dupe `uncaught_fault.frames` (and any owned
     `message`) into `arena` while rendering `pending_error`; wrap
     `startTaskDrain`'s `execWith` in `closeUncaught` for uniformity.
   - *Tests*: uncaught top-level and host-entry tests (`capi_close_test.zig`,
     `interp_uncaught_test.zig`) asserting pre-unwind traceback survives both
     normal `__close` completion and `__close`-replaced errors; error object
     whose `__tostring` opens a `<close>` local and raises (both via
     `escapeHostEntry` and via top-level `describeFault` with no outer
     `<close>`); swallowed nested host-entry error with `<close>` (including
     `sink == null`) followed by an outer uncaught error with no `<close>`;
     nested host entry failing inside an outer escape's `__close`;
     `describeFault` returning `arena`-owned `frames` freeable via
     `gpa.free(fault.frames)` (matching `wasm_entry.zig:596, 866`);
     allocation-count test asserting caught `pcall`/`xpcall`, coroutine death,
     and uncaught without `<close>` allocate zero `uncaught_fault` state.
4. **`fix(vm): unwind frames before calling each __close handler in closeUnwound`**
   - Rewrite `Vm.closeUnwound` to read `fpc` and `closeCursor(i, self.depth)`
     first, drop `[i + 1 .. self.depth)` (`closeUpvaluesFrom`,
     `dropRegionActivationsFromDepth`, rewind `f.pc = fpc`, `f.in_flight = true`,
     assert `slot + 1 <= self.tags.len`, drop `keep` and substitute
     `StackOverflow` when `slot + 1 + keep_len > self.tags.len` before re-seating
     at `new_top`), and run `closeFrameVars` — never returning a catchable error.
   - *Tests (tier 0, `--trace`, `--jit-native`)*:
     - Shallow and depth-`200` `<close>` recovery across `pcall`, `xpcall`,
       uncaught, coroutine (`resume` & `wrap`), `coroutine.close`, `task`, and
       host entry after `deep()` overflows (including traced native `deep()`).
     - Multi-frame close order, upvalues detached before slot reuse, JIT region
       activation cleanup (`--jit-native`), and `debug.traceback()` depth inside
       `__close` vs inside `xpcall`.
     - Register-heavy callee overflow (`stack_slots`) recovering for outer Lua
       `__close`; 65k-vararg `fi` using the register reserve; `xpcall` handler
       returning a large multret span when a `<close>` frame's `new_top` is
       near `66,048`; handler overflow inside the `220`/`66,047` slack
       replacing `err` for remaining handlers; mid-`close`/`ret_close` overflow
       asserting the **exact invocation count** of every handler (`477cfbd5`'s
       test checks only `n[1]`, which passes on double-close).
     - Explicit `collect()` (and GC-stress) inside post-overflow `__close` at a
       `foo(1, deep())` call site (`call_pc + 1` multret consumer), verifying
       both the `<close>` local and a captured open upvalue survive; plus
       debugger/history tests (`debug/error_test.zig`, `capi_history_test.zig`).

#### Status of the five existing stack-overflow `__close` tests

The five existing tests in `src/capi_close_test.zig` (`"doc 76 §6.2: a __close
with no room for its frame fails alone, out of a host entry and in one"`,
`at(197)`) and `src/interp_uncaught_test.zig` (`push(197, f)` and `n = 65508`
for normal exit, hot loop, varargs, and uncaught/coroutine) all test a **normal
scope exit** (`close` / `ret_close` in `closeStep` + `closeRaised`) hitting `200`
or `65,536` before any unwinding begins. Because D9 preserves `477cfbd5`'s rule
for normal-exit closes (`depth_limit = 200`, `reg_limit = 65,536` in `closeStep`,
`closeRaised`, and `callClose`), **none of those five tests change** — all five
stay green as written, pinning normal-exit exhaustion while Commit 4's new tests
pin error-unwind slack at `200 + 20` and `65,536 + 512`.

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

None; Q1–Q4 became D5–D8 (2026-11-01) and §6.5's Q1–Q3 became D9–D11
(2026-12-24).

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
