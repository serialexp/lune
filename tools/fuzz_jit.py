#!/usr/bin/env python3
"""Program fuzzer: generated programs must print the same on every tier.

Each (shape, seed) names one program. It runs on tier 0 (the bytecode
interpreter), `--trace` (tier 1a) and `--trace --jit-native` (tier 1b), and
the exit code and output of the traced runs must match tier 0's. A program
that differs is named by its shape and seed and kept on disk.

    tools/fuzz_jit.py 0-999                      # every shape, 1000 seeds each
    tools/fuzz_jit.py 0-9999 --shape glue        # one shape (repeatable)
    tools/fuzz_jit.py 1234 --shape glue --show   # print a program, run nothing
    tools/fuzz_jit.py 0-999 --also-mahina BIN    # a second binary (a Debug build)
    tools/fuzz_jit.py 0-999 --variants           # more tiering settings per seed

Shapes:

    general   branches, calls, closures, methods, metamethods, `pcall` and
              loops nested in each other, a bit of everything
    frames    hot branches inside `pcall`, `xpcall` and metamethod frames
              (doc 89 §6.19)
    glue      loops joined by returns and calls (doc 87); the same function is
              entered plainly, as a handler and protected
    multret   calls that take every result of another call, and whose callee
              changes, so a guard fails with the results pending (doc 89 §6.18)
    memory    loads and stores through constant and variable keys, where a later
              call passes one table twice or one key under two names
    closures  closure factories producing closed, open-here and foreign-coroutine
              upvalues invoked in varying orders across warm and hot loops

A program that no trace covers only compares tier 0 with itself, so
`tools/test_fuzz_jit.py` checks that the programs of every shape trace.

This is a tool to run on purpose, after a change to the recorder or an
executor. It is not part of `just test`: what it finds depends on the seeds.
Turn what it finds into a test. `tools/test_fuzz_jit.py` tests the generator.

Assumes mahina is built:  zig build -Doptimize=ReleaseFast  (or pass --mahina).
`just fuzz` builds ReleaseFast and Debug and passes both.
"""

import argparse
import concurrent.futures
import contextlib
import hashlib
import os
import random
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "bench"))
import run as R  # noqa: E402

DEFAULT_MAHINA = os.path.join(ROOT, "zig-out", "bin", "mahina")
DEFAULT_OUT = os.path.join(ROOT, "zig-out", "fuzz")

# Every event a looping function is installed for, so that one function can be
# entered from any instruction that calls a handler.
EVENTS = ("index", "newindex", "add", "sub", "unm", "len", "concat", "lt", "le", "eq",
          "tostring", "close", "call")


class Program:
    """The text of one program and the random choices that make it."""

    def __init__(self, rng):
        self.r = rng
        self.lines = []
        self.depth = 0
        self.names = 0

    def source(self):
        self.build()
        return "\n".join(self.lines) + "\n"

    def add(self, line):
        self.lines.append("  " * self.depth + line)

    @contextlib.contextmanager
    def block(self, head, end="end"):
        self.add(head)
        self.depth += 1
        yield
        self.depth -= 1
        self.add(end)

    def fresh(self, prefix):
        self.names += 1
        return f"{prefix}{self.names}"

    def chance(self, p):
        return self.r.random() < p

    def loop(self, n, step):
        """A loop over j = 1..n, of any kind, on one line."""
        return self.r.choice([
            f"for j = 1, {n} do {step} end",
            f"for j = 1, {n} do {step} end",
            f"for j = {n}, 1, -1 do {step} end",
            f"local j = 0 while j < {n} do j = j + 1 {step} end",
            f"local j = 0 repeat j = j + 1 {step} until j >= {n}",
        ])

    def handler_objects(self, f):
        """Two objects whose every metamethod is `f`, and a table holding one."""
        events = ", ".join(f"__{e} = {f}" for e in EVENTS)
        self.add(f"local {f}m = {{ {events} }}")
        self.add(f"local {f}o, {f}p = setmetatable({{}}, {f}m), setmetatable({{}}, {f}m)")
        self.add(f"local {f}b = {{ {f}o }}")

    def entry(self, f, k):
        """An expression that enters `f` as a handler or protected."""
        o = f"{f}o"
        args = ", ".join([k, "7", "8", "9", "1"][:self.r.randrange(6)])
        # The arguments of a `__call` shift by one, past the caller's window
        # when there are enough of them.
        return self.r.choice([
            f"{o}[{k}]", f"{f}b[1][{k}]", f"({o} + {k})", f"({k} - {o})", f"(-{o})",
            f"#{o}", f"({o} .. 'x')", f"({o} < {f}p and 1 or 2)",
            f"({o} == {f}p and 1 or 2)", f"#`{{{o}}}`",
            f"(select(2, pcall({f}, {o}, {k})))",
            f"(select(2, xpcall({f}, eh, {o}, {k})))",
            f"{o}({args})", f"{o}({args})", f"{o}({args})",
        ])

    def entry_statement(self, f, k):
        o = f"{f}o"
        return self.r.choice([
            f"{o}[{k}] = 1", f"{f}b[1][{k}] = 1", f"do local c <close> = {o} end",
            f"pcall({f}, {o})", f"xpcall({f}, eh, {o})", f"{f}({o})",
        ])


class General(Program):
    """Helpers of the given kinds, called from branches in a hot loop.

    Kinds: p plain function, e function that may raise, c pair of closures,
    m method, o object with a metamethod per event, L looping function that
    is also a handler.
    """

    def __init__(self, rng, kinds):
        super().__init__(rng)
        self.kinds = kinds
        self.helpers = []  # (name, kind)

    def build(self):
        self.add("local t = { 1, 2, 3, 4, 5, 6, 7 }")
        self.add("local u = { 1, 2.5, 3, 4.25, 5 }")
        self.add("local g1 = {} for i = 1, 64 do g1[i] = i end")
        self.add("local rec = { x = 1, y = 2.5, n = 0, c = 0 }")
        self.add("local cnt = 0")
        self.add("local function pick(ok, v, w) return v, w end")
        self.add("local function eh(e) return e + 0.5 end")
        self.add("local function pc(f, i, x) local ok, v = pcall(f, i, x) if ok then return v end return v % 13 end")
        self.add("local function xp(f, i, x) local ok, v = xpcall(f, eh, i, x) return v end")
        for n in range(self.r.randrange(1, 5)):
            self.helper(f"f{n}", self.r.choice(self.kinds))
        if self.chance(.3):
            with self.block("local co = coroutine.wrap(function()", "end)"):
                self.main(in_coroutine=True)
            self.add("for _ = 1, 3 do local ok, a, b = pcall(co) print(ok, a, b) end")
        else:
            self.main()
        if self.chance(.3):
            with self.block("do"):
                self.main()
        self.add("local h = 0 for i = 1, 64 do h = (h * 31 + g1[i]) % 1000003 end")
        self.add("print(h, rec.x, rec.y, rec.c, cnt)")

    def cond(self, v):
        m = self.r.choice([2, 3, 4, 5, 7])
        k = self.r.randrange(m)
        return self.r.choice([
            f"t[{v} % 7 + 1] > {self.r.randrange(1, 7)}", f"{v} % {m} == {k}",
            f"{v} % {m} ~= {k}", f"{v} < {self.r.choice([150, 700, 1500])}",
            f"u[{v} % 5 + 1] > 2.7", f"t[{v} % {m} + 1] == {k + 1}",
        ])

    def expr(self, scope):
        a, b = self.r.choice(scope), self.r.choice(scope)
        return self.r.choice([
            a, f"{a} + {b}", f"{a} * {self.r.choice(['2', '0.5', '3'])}", f"{a} - {b}",
            self.r.choice(["1", "2", "3", "0.5"]), "u[i % 5 + 1]",
            f"rec.{self.r.choice('xy')} + {a}", "g1[i % 64 + 1]",
            f"{a} % 1000 + {b} % 77",
        ])

    def call(self, scope):
        if not self.helpers:
            return self.expr(scope)
        f, kind = self.r.choice(self.helpers)
        x = self.r.choice(scope)
        if kind == "e" or (kind == "p" and self.chance(.6)):
            return self.r.choice([
                f"pc({f}, i, {x})", f"xp({f}, i, {x})", f"(pick(pcall({f}, i, {x})))",
                f"(pick(xpcall({f}, eh, i, {x})))", f"(select(2, pcall({f}, i, {x})))",
            ])
        if kind == "p":
            return f"{f}(i, {x})"
        if kind == "c":
            return f"{f}[i % 2 + 1](i, {x})"
        if kind == "m":
            return f"{f}:go(i, {x})"
        if kind == "L":
            return self.r.choice([f"{f}F(i)", f"{f}F(i)", f"{f}G(i)", self.entry(f, "i")])
        return self.r.choice([
            f"{f}[i]", f"({f} + i)", f"(i - {f})", f"(-{f})", f"#{f}",
            f"({f} < {f}b and 1 or 2)", f"({f} <= {f}b and 3 or 4)",
            f"({f} == {f}b and 5 or 6)", f"{f}d[1][i]", f"{f}r[i][i % 5 + 1]",
            f"#`{{{f}}}`", f"({f} .. 'k')", f"({f} * 5)",
        ])

    def object_statement(self, scope):
        objects = [f for f, kind in self.helpers if kind == "o"]
        if not objects:
            return
        g, x = self.r.choice(objects), self.r.choice(scope)
        self.add(self.r.choice([
            f"{g}[i] = {x}", f"{g}.zz = {x}", f"{g}d[1][i] = {x}",
            f"{g}r[i][i % 5 + 1] = {x} % 1000", f"do local c <close> = {g} end",
            f"do local c <close> = {g} local d <close> = {g}b end",
            f"if {g} < {g}b then rec.x = rec.x + 1 else rec.x = rec.x + 2 end",
            f"if {g} <= {g}b then rec.x = rec.x + 1 else rec.x = rec.x + 2 end",
            f"if {g} == {g}b then rec.x = rec.x + 1 else rec.x = rec.x + 2 end",
            f"if {g} < {g}b then cnt = cnt + 1 end",
            f"if not ({g} <= {g}b) then cnt = cnt + 2 end",
            f"if {g} ~= {g}b then cnt = cnt + 1 else cnt = cnt + 3 end",
        ]))

    def body(self, scope, counter=None, nesting=0, returns=False):
        """Statements over the locals in `scope`; the locals after them."""
        scope = list(scope)
        for _ in range(self.r.randrange(1, 4)):
            c = self.r.randrange(14)
            if c >= 12:
                self.object_statement(scope)
            elif c <= 2:
                v = self.fresh("v")
                self.add(f"local {v} = {self.call(scope) if self.chance(.45) else self.expr(scope)}")
                scope.append(v)
            elif c <= 5 and nesting < 2:
                self.add(f"if {self.cond('i')} then")
                self.depth += 1
                self.body(scope, counter, nesting + 1, returns)
                if returns and self.chance(.6):
                    self.add(f"do return {self.expr(scope)} end")
                self.depth -= 1
                if self.chance(.5):
                    self.add("else")
                    self.depth += 1
                    self.body(scope, counter, nesting + 1, returns)
                    self.depth -= 1
                self.add("end")
            elif c == 6:
                self.add(f"g1[i % 64 + 1] = {self.expr(scope)} % 1000")
            elif c == 7:
                self.add(f"rec.{self.r.choice('xy')} = {self.expr(scope)} % 1000")
            elif c == 8 and counter:
                self.add(f"{counter} = {counter} + 1")
            elif c == 9 and len(scope) > 1:
                a, b = self.r.sample(scope, 2)
                if a not in ("i", "j") and b not in ("i", "j"):
                    self.add(f"{a}, {b} = {b}, {a}")
            elif c == 10 and self.chance(.3):
                self.add(f"local z = tostring({self.r.choice(scope)}) cnt = cnt + #z")
            elif c == 11 and nesting < 2 and self.chance(.4):
                with self.block(f"for j = 1, {self.r.randrange(1, 5)} do"):
                    self.body(scope + ["j"], counter, nesting + 1)
            else:
                v = self.r.choice(scope)
                if v not in ("i", "j"):
                    self.add(f"{v} = {self.call(scope) if self.chance(.4) else self.expr(scope)}")
        return scope

    def helper(self, f, kind):
        build = {"p": self.function, "e": self.function, "c": self.closures,
                 "m": self.method, "o": self.object, "L": self.looping}[kind]
        build(f, kind)
        self.helpers.append((f, kind))

    def function(self, f, kind):
        with self.block(f"local function {f}(i, a)"):
            scope = self.body(["i", "a"], returns=True)
            if self.chance(.15):
                self.add(f"if i % 11 == 3 and a ~= a + 1 and i > 4 then return {f}(i // 2, 1) end")
            if kind == "e":
                self.add(f"if i % {self.r.choice([97, 41, 311])} == 5 then error(i, 0) end")
            second = f", {self.expr(scope)}" if self.chance(.4) else ""
            self.add(f"return {self.expr(scope)}{second}")

    def closures(self, f, _):
        with self.block(f"local function {f}k(k)"):
            self.add("local n = 0")
            with self.block("return function(i, a)"):
                scope = self.body(["i", "a", "k"], self.r.choice([None, "n"]), returns=True)
                self.add(f"return {self.expr(scope)}")
        self.add(f"local {f} = {{ {f}k(1), {f}k(100.5) }}")

    def method(self, f, _):
        with self.block(f"local {f}c = {{ go = function(self, i, a)", "end }"):
            scope = self.body(["i", "a", "self.w"], returns=True)
            self.add(f"return {self.expr(scope)}")
        self.add(f"local {f} = setmetatable({{ w = 3 }}, {{ __index = {f}c }})")

    def object(self, f, _):
        self.add(f"local {f}m = {{}}")
        for event, params in [
            ("index", "o, i"), ("add", "o, i"), ("sub", "i, o"), ("mul", "o, q"),
            ("unm", "o"), ("len", "o"), ("lt", "o, y"), ("le", "o, y"), ("eq", "o, y"),
            ("concat", "o, q"), ("newindex", "o, i, a"), ("tostring", "o"), ("close", "o"),
        ]:
            with self.block(f"{f}m.__{event} = function({params})"):
                self.handler_body(event)
        self.add(f"local {f}, {f}b = setmetatable({{ v = 3 }}, {f}m), setmetatable({{ v = 1.5 }}, {f}m)")
        self.add(f"local {f}d = {{ {f} }}")
        self.add(f"local {f}w = {{ {{ 1, 2, 3, 4, 5 }}, {{ 5, 4.5, 3, 2, 1 }} }}")
        self.add(f"local {f}r = setmetatable({{}}, {{ __index = function(_, k) "
                 f"if {self.cond('k')} then return {f}w[1] end return {f}w[2] end }})")

    def handler_body(self, event):
        self.add("rec.c = rec.c + 1")
        if event == "newindex":
            self.add("local i = i == 'zz' and rec.n or i")
        else:
            self.add("local a = o.v")
        if event not in ("index", "add", "sub", "newindex"):
            self.add("local i = rec.n")
        scope = ["i", "a"]
        if self.chance(.5):
            # Often a leaf: handlers that call each other's objects get deep.
            helpers = self.helpers
            if self.chance(.6):
                self.helpers = []
            numeric = event in ("index", "add", "sub", "mul", "unm", "len")
            scope = self.body(scope, nesting=1, returns=numeric)
            self.helpers = helpers
        if event in ("lt", "le", "eq"):
            if self.chance(.6):
                thresh = self.r.choice([70, 75, 80, 90])
                op_cmp = self.r.choice(["<", ">="])
                self.add(f"return i {op_cmp} {thresh}")
            else:
                self.add(f"if {self.cond('i')} then return {self.cond('i')} end")
                self.add("return a > 2")
        elif event == "tostring":
            self.add(f"if {self.cond('i')} then return 'ab' end")
            self.add("return 'c'")
        elif event in ("newindex", "close"):
            self.add(f"if {self.cond('i')} then cnt = cnt + 1 else rec.x = a end")
        else:
            self.add(f"if {self.cond('i')} then return {self.expr(scope)} end")
            self.add(f"return {self.expr(scope)}")

    def looping(self, f, _):
        def loop(n):
            step = f"s = (s + {self.r.choice(['g1[j]', 'g1[j % 64 + 1]', 'u[j % 5 + 1]', 'j'])}) % 1009"
            if self.chance(.3):
                step += f" if {self.cond('j')} then s = s + {self.r.choice(['1', '0.5', 'j'])} end"
            return self.loop(n, step)

        self.add(f"local {f}q = {{ n = 0 }}")
        self.add(f"local function {f}L(n) local s = 0 {loop('n')} return s end")
        with self.block(f"local function {f}()"):
            if self.chance(.8):
                skip = self.r.choice(["< 0", "% 2 == 0", "== 0"])
                self.add(f"if {f}q.n {skip} then return {self.r.choice(['1', '2.5'])} end")
            self.add(f"local s = 0 {loop(self.r.randrange(1, 40))} return s + {f}q.n % 10")
        self.handler_objects(f)
        for g in "FG":
            with self.block(f"local function {f}{g}(i)"):
                results = []
                for _ in range(self.r.randrange(2, 6)):
                    if self.chance(.45):
                        self.add(self.r.choice([
                            f"{f}q.n = {self.r.choice(['i', '-1', '0', 'i // 2'])}",
                            self.entry_statement(f, "i"), self.entry_statement(f, "i"),
                        ]))
                    x = self.fresh("x")
                    enter = self.r.choice([f"{f}()", f"{f}L({self.r.randrange(1, 30)})",
                                           self.entry(f, "i"), self.entry(f, "i"), self.entry(f, "i")])
                    self.add(f"local {x} = {enter}")
                    results.append(x)
                self.add("return " + " + ".join(results))

    def main(self, in_coroutine=False):
        n = self.r.choice([900, 2500, 4000])
        self.add("local s, w = 0, 1.5")
        head, end = self.r.choice([
            (f"for i = 1, {n} do", "end"),
            (f"local i = 0 while i < {n} do i = i + 1", "end"),
            (f"for r = 1, {n // 40} do for i = 1, 40 do", "end end"),
            (f"for r = 1, {n // 40} do for i, vv in ipairs(g1) do", "end end"),
            (f"for r = 1, {n // 20} do for i = 1, 10 do s = s + {self.call(['i', 's'])} % 1000 end "
             "for i = 1, 10 do", "end end"),
        ])
        with self.block(head, end):
            self.add("rec.n = i")
            scope = self.body(["i", "s", "w"])
            self.add(f"s = (s + {self.call(scope)}) % 100003")
            self.add(f"w = {self.call(scope)} % 1000")
            if self.chance(.3):
                self.add(f"s = (s + {self.call(scope)} * {self.call(scope)}) % 100003")
            if in_coroutine and self.chance(.5):
                self.add("if i % 50 == 0 then coroutine.yield(s) end")
        objects = [f for f, kind in self.helpers if kind == "o"]
        if objects and self.chance(.7):
            g = self.r.choice(objects)
            op = self.r.choice(["<", "<=", "=="])
            k_lim = self.r.choice([85, 100, 120])
            pads = " ".join("if k > 0 then p = p + 1 end" for _ in range(self.r.randrange(1, 5)))
            self.add("rec.n = 0")
            if self.chance(.5):
                self.add(
                    f"do local k, p = 0, 0 repeat k = k + 1 rec.n = k {pads} "
                    f"if k >= {k_lim} then break end until {g} {op} {g}b "
                    f"s = (s + k + p) % 100003 end"
                )
            else:
                self.add(
                    f"do local k, p = 0, 0 while {g} {op} {g}b do k = k + 1 rec.n = k {pads} "
                    f"if k >= {k_lim} then break end end "
                    f"s = (s + k + p) % 100003 end"
                )
        self.add("return s, w" if in_coroutine else "print(s, w)")


class Glue(Program):
    """Helpers that loop, called one after another from a hot caller.

    `h<n>` is entered plainly, as every kind of handler and protected, and
    returns early or loops depending on `q.n`, so the depth at which a loop
    starts keeps its proto but changes its frame.
    """

    def build(self):
        self.add("local t = {} for i = 1, 64 do t[i] = i end")
        self.add("local u = {} for i = 1, 64 do u[i] = i * 0.5 end")
        self.add("local q = { n = 0, c = 0 }")
        self.add("local function eh(e) return 1 end")
        self.handlers = self.r.randrange(1, 4)
        for h in range(self.handlers):
            self.helper(h)
        callers = self.r.randrange(1, 3)
        for n in range(callers):
            self.caller(n)
        call = "f0(k)" if callers == 1 else self.r.choice(
            ["f0(k) + f1(k)", "(k % 3 == 0 and f0 or f1)(k)"])
        rounds, laps = self.r.choice([4, 20, 40]), self.r.choice([100, 40, 250])
        hot = f"for r = 1, {rounds} do for k = 1, {laps} do a = (a + {call}) % 1000003 end end"
        if self.chance(.2):
            self.add(f"local co = coroutine.wrap(function() local a = 0 {hot} return a end)")
            self.add("print(pcall(co))")
        else:
            self.add("local a = 0")
            self.add(hot)
            self.add("print(a)")
        self.add("local s = 0 for i = 1, 64 do s = s + t[i] end print(s, q.c)")

    def sum_loop(self, n):
        step = f"s = s + {self.r.choice(['t[j]', 't[j]', 't[j]', 'u[j]', 'j'])}"
        if self.chance(.15):
            step += f" if j % {self.r.choice([2, 3, 7])} == 1 then s = s + 1 end"
        return self.loop(n, step)

    def helper(self, h):
        self.add(f"local function in{h}(n) local s = 0 {self.sum_loop('n')} return s end")
        early = self.r.choice(["q.n < 0", "q.n < 0", "q.n < 0", "q.n % 16 == 0", "q.n > 900"])
        effect = "" if self.chance(.6) else self.r.choice(["q.c = q.c + 1 ", "t[1] = 1 "])
        with self.block(f"local function h{h}({self.r.choice(['', 'o', 'o, k', 'o, k, z'])})"):
            self.add("q.c = q.c + 1")
            self.add(f"if {early} then return {self.r.choice(['1', '1', '2.5'])} end")
            self.add(f"local s = 0 {self.sum_loop(self.r.randrange(2, 40))}")
            self.add(f"{effect}return s + {self.r.choice(['1', 'q.n', '0.5'])}")
        self.handler_objects(f"h{h}")
        before = self.r.choice(["", f"local a = in{h}(9) "])
        self.add(f"local function w{h}(k) {before}return h{h}(h{h}o, k) + 0 end")

    def plain(self):
        h = self.r.randrange(self.handlers)
        return self.r.choice([f"in{h}({self.r.randrange(2, 40)})", f"in{h}({self.r.randrange(2, 40)})",
                              f"h{h}(h{h}o, k)", f"w{h}(k)"])

    def handled(self):
        return self.entry(f"h{self.r.randrange(self.handlers)}", "k")

    def caller(self, n):
        with self.block(f"local function f{n}(k)"):
            results = []
            for _ in range(self.r.randrange(2, 7)):
                if self.chance(.3):
                    self.add(self.r.choice(["q.n = -1", "q.n = -1", "q.n = k"]))
                if self.chance(.15):
                    self.add(self.entry_statement(f"h{self.r.randrange(self.handlers)}", "k"))
                    continue
                x = self.fresh("x")
                self.add(f"local {x} = {self.plain() if self.chance(.6) else self.handled()}")
                results.append(x)
            self.add("q.n = k")
            self.add(f"local y = {self.handled() if self.chance(.6) else self.plain()}")
            self.add("return " + " + ".join(results + ["y"]))


class Multret(Program):
    """Consumers that take every result of a producer, and change callee.

    The count a producer returns changes too: a lap run on tier 0 just before
    the failing guard leaves a different result count behind than the one the
    exit must publish.
    """

    CONSUMERS = ("math.min", "math.max", "last", "third", "count", "total")

    def build(self):
        self.n = self.r.choice([100, 200, 400])
        self.add("local t = {} for i = 1, 64 do t[i] = i end")
        self.add("local seen = { 0 }")
        self.add("local function eh(e) return 1 end")
        self.add("local function last(...) return (select(-1, ...)) end")
        self.add("local function third(a, b, c) return c or b or a end")
        self.add("local function count(...) return select('#', ...) end")
        self.add("local function total(...) local s = 0 for _, v in ipairs({ ... }) do s = s + v end return s end")
        self.add("local function outer(fn, i, make) local v = fn(make(i)) return v + 1 end")
        self.add("local function tail(fn, i, make) return fn(make(i)) end")
        self.producers = []
        for n in range(self.r.randrange(1, 4)):
            self.producer(f"g{n}")
        self.tables = self.r.randrange(1, 3)
        for n in range(self.tables):
            self.callees(f"fs{n}")
        for n in range(self.tables):
            self.add(f"local o{n} = setmetatable({{}}, {{ __index = function(_, k) "
                     f"return fs{n}[k]({self.arguments('k')}) end }})")
        self.r.choice([self.flat, self.laps, self.scan])()
        self.add("print(s, seen[1])")

    def values(self, most=10):
        """1 to `most` results, some past any register window."""
        n = self.r.choice([1, 1, 2, 2, 3, self.r.randrange(1, most + 1)])
        return ", ".join(["i"] + [
            self.r.choice([f"i + {k}", f"i - {k}", "i * 0.5", "t[i % 64 + 1]", str(k)]) for k in range(1, n)])

    def producer(self, g):
        def result():
            inner = self.r.choice(self.producers) if self.producers and self.chance(.35) else None
            if inner:
                return self.r.choice([f"{inner}(i)", f"i, {inner}(i)", f"2, i, {inner}(i)"])
            return self.values()

        rare = self.r.choice([f"i == {self.n - 1}", f"i % {self.r.choice([2, 3, 10, 33])} == 0", None])
        with self.block(f"local function {g}(i)"):
            if rare:
                self.add(f"if {rare} then return {result()} end")
            self.add(f"return {result()}")
        self.producers.append(g)

    def callees(self, fs):
        """One callee per index: one that is common and one that is not."""
        a, b = self.r.sample(self.CONSUMERS, 2)
        rare = self.r.choice([f"i == {self.n}", f"i == {self.n // 2}", f"i > {self.n // 2} and i % 2 == 0",
                              f"i % {self.r.choice([7, 25])} == 0"])
        self.add(f"local {fs} = {{}} for i = 1, {self.n} do {fs}[i] = ({rare}) and {a} or {b} end")

    def arguments(self, i):
        g = self.r.choice(self.producers)
        return self.r.choice([f"{g}({i})", f"{g}({i})", f"{g}({i})", f"{i}, {g}({i})", f"1, {i}, {g}({i})"])

    def consume(self, i):
        n, g = self.r.randrange(self.tables), self.r.choice(self.producers)
        call = f"fs{n}[{i}]({self.arguments(i)})"
        return self.r.choice([
            call, call, call, f"outer(fs{n}[{i}], {i}, {g})", f"tail(fs{n}[{i}], {i}, {g})", f"o{n}[{i}]",
            f"(select(2, pcall(fs{n}[{i}], {self.arguments(i)})))",
            f"(select(2, xpcall(outer, eh, fs{n}[{i}], {i}, {g})))",
            f"#{{ {self.arguments(i)} }}", f"math.max({self.arguments(i)})",
        ])

    def lap(self, i):
        """One iteration: effects, so an exit can't replay it, then consumers."""
        for _ in range(self.r.randrange(1, 4)):
            if self.chance(.7):
                self.add("seen[1] = seen[1] + 1")
            if self.chance(.15):
                self.add(f"t[{i} % 64 + 1] = {i}")
            self.add(f"s = (s + {self.consume(i)}) % 1000003")

    def flat(self):
        self.add("local s = 0")
        with self.block(f"for i = 1, {self.n} do"):
            if self.chance(.4):
                self.add(self.loop(16, "s = s + j"))
            self.lap("i")

    def laps(self):
        """The loop again and again, with a callee replaced between laps."""
        with self.block("local function run()"):
            self.add("local s = 0")
            with self.block(f"for i = 1, {self.n} do"):
                self.lap("i")
            self.add("return s")
        self.add("local s = 0")
        with self.block(f"for r = 1, {self.r.choice([2, 5, 12])} do"):
            self.add("s = s + run()")
            self.add(f"fs0[{self.r.randrange(1, self.n + 1)}] = {self.r.choice(self.CONSUMERS)}")

    def scan(self):
        """A plain loop in one helper, then the consumers' loop in the next."""
        self.add(f"local data = {{}} for i = 1, 16 do data[i] = i * {self.n // 16} end")
        self.add("local function sum(d) local s = 0 for i = 1, #d do s = s + d[i] end return s end")
        with self.block("local function scan(d)"):
            self.add("local k, s = 1, 0")
            with self.block("while k <= #d do"):
                self.add("local i = d[k]")
                self.lap("i")
                self.add("k = k + 1")
            self.add("return s")
        rounds = self.r.choice([80, 200])
        self.add("local s = 0")
        with self.block(f"for r = 1, {rounds} do"):
            if self.chance(.6):
                self.add(f"if r == {rounds - 1} then data[16] = {self.n - 1} end")
            if self.chance(.6):
                self.add(f"if r == {rounds} then fs0[data[1]] = {self.r.choice(self.CONSUMERS)} end")
            self.add("s = (s + sum(data) + scan(data)) % 1000003")


class Memory(Program):
    """Loads and stores that may or may not name the same cell.

    One body reads and writes three tables, fresh tables, a grid and upvalue
    cells through constant and variable keys. It gets hot with every handle
    and key distinct. Later calls pass the same table twice, or a variable
    key equal to a constant one, so anything the JIT took for distinct on the
    first call is not. Every call prints its result and the tables.

    A program that traces nothing tests nothing here, so
    `tools/test_fuzz_jit.py` checks that these commit hash loads and stores.
    """

    FIELDS = ("x", "y", "z")
    INDICES = ("i", "j", "i + 1", "i + 2", "j + 1", "1", "2", "3", "m")
    PARAMETERS = "a, b, c, k, l, i, j, m, v, w"

    def build(self):
        self.effects = self.chance(.35)
        self.fresh_tables = self.chance(.35)
        self.grid = self.chance(.2)
        self.cells = self.chance(.25)
        self.nils = self.chance(.2)
        # How often a hash key is a variable, for the stores and for the loads.
        # A program that only ever does one of the two reaches optimizations
        # that a mixed one gives up on.
        self.variable_store = self.r.choice([0, 0, .3, .6, 1])
        self.variable_load = self.r.choice([0, .3, .6, 1, 1])
        self.hash = self.r.choice([.3, .6, .9])
        self.setup()
        with self.block(f"local function body({self.PARAMETERS}, q)"):
            self.body()
        self.r.choice([self.straight, self.straight, self.swapped, self.protected, self.function_roots,
                       self.recursive, self.local_table, self.type_change])()
        self.calls()

    def setup(self):
        self.add("local kept, rare = {}, -1")
        self.add("local mt = { __index = function(t, k) return 6 end }")
        self.add("local function make(o) return { x = 1 + o, y = 2, z = 3 + o, 1, 2, 3 + o, 4, 5, 6, 7, 8 } end")
        with self.block("local function show(t)"):
            self.add("local r = {}")
            self.add("for i = 1, #t do r[#r + 1] = tostring(rawget(t, i)) end")
            self.add("for _, k in ipairs({ 'x', 'y', 'z', 'n1', 'n2' }) do r[#r + 1] = tostring(rawget(t, k)) end")
            self.add("print(table.concat(r, ','))")
        if self.cells:
            self.add("local function cell() local n = 0 return function() return n end, function(x) n = x end end")
            self.add("local get1, set1 = cell()")
            self.add("local get2, set2 = cell()")
        if self.grid:
            self.add("local g, h = {}, {}")
            self.add("for r = 1, 6 do g[r], h[r] = {}, {} for c = 1, 6 do g[r][c], h[r][c] = r * c, r + c end end")
            self.add("g[1][1] = 1 h[1][1] = 2")

    def table(self):
        if self.fresh_tables and self.chance(.35):
            return self.r.choice(["e", "f"])
        return self.r.choice(["a", "a", "b", "c"])

    def cell(self, variable):
        """A table cell, whose key if in the hash part is variable that often."""
        t = self.table()
        if not self.chance(self.hash):
            return f"{t}[{self.r.choice(self.INDICES)}]"
        if self.chance(variable):
            return f"{t}[{self.r.choice(['k', 'k', 'l'])}]"
        return f"{t}.{self.r.choice(self.FIELDS)}"

    def grid_cell(self):
        return f"{self.r.choice('gh')}[{self.r.choice('ij2')}][{self.r.choice('ij3')}]"

    def load(self):
        if self.cells and self.chance(.3):
            value = self.r.choice(["get1()", "get2()"])
        elif self.grid and self.chance(.4):
            value = self.grid_cell()
        elif self.chance(.12):
            value = f"#{self.table()}"
        else:
            value = self.cell(self.variable_load)
            if self.nils or self.effects or value[0] in "ef":
                value = f"({value} or 0)"
        self.add(f"s = s + {value}{self.r.choice(['', ' * 2', ' * 3'])}")

    def store(self):
        if self.cells and self.chance(.3):
            return self.add(self.r.choice(["set1(q)", "set2(q + 9)"]))
        if self.grid and self.chance(.4):
            return self.add(f"{self.grid_cell()} = {self.r.choice(['q', 'q + 5'])}")
        value = self.r.choice(["q", "q + 7", "q * 2", "q + 100", "v", "v", "w", "3", "2.5", "-0.0"])
        if self.nils and self.chance(.1):
            value = "nil"
        self.add(f"{self.cell(self.variable_store)} = {value}")

    def effect(self):
        t = self.table()
        self.add(self.r.choice([
            f"table.insert({t}, q)", f"table.insert({t}, 1, q)", f"{t}[#{t} + 1] = q",
            f"if #{t} > 9 then table.remove({t}) end", f"table.move(a, 1, 3, 2, {t})", f"table.sort({t})",
            f"{t}.n{self.r.choice('12')} = q", f"s = s + ({t}.{self.r.choice(['zz', 'n1'])} or 1)",
            f"setmetatable({t}, {self.r.choice(['mt', 'mt', 'nil'])})",
            f"s = s + (table.isfrozen({t}) and 1 or 0)", f"if q == rare then table.freeze({t}) end",
            f"kept.t = {t}", "if kept.t then kept.t.x = q end", f"kept[1] = {t} kept[1][2] = q",
            f"local d = table.clone({t}) d[1] = q s = s + (d[k] or 0) + ({t}[1] or 0)",
            "local d = { q, x = q } kept.d = d d.x = q + 1 s = s + kept.d.x",
            f"for _ in pairs({t}) do s = s + 1 end",
            f"for n = 1, 3 do s = s + ({t}[n] or 0) {t}[n] = q end",
            f"if q == rare then {t}.x = 1.5 end", "s = s + (q % 37 == 0 and 1 or 0)", "if v ~= 11 then s = s + 1 end",
            f"s = s + select(2, pcall(function() return q + ({t}.y or 0) end))",
            f"string.gsub('abc', '%w', function(m) {t}.y = q return m end)",
            f"do local d <close> = setmetatable({{}}, {{ __close = function() {t}.x = q end }}) s = s + 1 end",
        ]))

    def probe(self):
        """Two stores, then a load of the first one's cell: is it still there?"""
        first, second = self.cell(self.variable_store), self.cell(self.variable_store)
        self.add(f"{first} = q")
        self.add(f"{second} = q + 1000")
        self.add(f"s = s + ({first} or 0)")

    def body(self):
        self.add("local s = 0")
        if self.fresh_tables:
            self.add("local e = { x = 1, y = 2, z = 3, 1, 2, 3 }")
            self.add(f"local f = {self.r.choice(['{}', '{ x = q }', 'table.clone(a)'])}")
        if self.chance(.7):
            # Stores before loads. The recorder delays a store that follows a
            # load, and gives up on a load that may read a delayed store, so
            # most programs in any other order trace nothing.
            for _ in range(self.r.randrange(0, 4)):
                self.store()
            if self.chance(.6):
                self.probe()
            for _ in range(self.r.randrange(1, 5)):
                self.load()
            if self.effects:
                self.effect()
            if self.chance(.3):
                self.store()
        else:
            for _ in range(self.r.randrange(3, 9)):
                if self.effects and self.chance(.3):
                    self.effect()
                else:
                    self.r.choice([self.load, self.store, self.probe])()
            self.load()
        self.add("return s")

    def straight(self):
        with self.block(f"local function run({self.PARAMETERS}, n)"):
            self.add("local s = 0")
            self.add(f"for q = 1, n do s = s + body({self.PARAMETERS}, q) end")
            self.add("return s")

    def swapped(self):
        """Two of the handles and the two keys trade places every lap."""
        with self.block(f"local function run({self.PARAMETERS}, n)"):
            self.add("local s = 0")
            with self.block("for q = 1, n do"):
                self.add(f"if q % 2 == 0 then s = s + body({self.PARAMETERS}, q)")
                self.add("else s = s + body(b, a, c, l, k, i, j, m, v, w, q) end")
            self.add("return s")

    def protected(self):
        with self.block(f"local function run({self.PARAMETERS}, n)"):
            self.add("local s, q = 0, 1")
            with self.block("while q <= n do"):
                self.add(f"s = s + (pcall(body, {self.PARAMETERS}, q) and 1 or 0) + body({self.PARAMETERS}, q)")
                self.add("q = q + 1")
            self.add("return s")

    def function_roots(self):
        """Callees that change, so the body is entered at its first instruction."""
        self.add("local fs = { body, function(...) return body(...) end, body,")
        self.add("  function(a, ...) local s = body(a, ...) return s end }")
        with self.block(f"local function run({self.PARAMETERS}, n)"):
            self.add("local s = 0")
            self.add(f"for q = 1, n do s = s + fs[(q * q + q // 3) % 4 + 1]({self.PARAMETERS}, q) end")
            self.add("return s")

    def recursive(self):
        with self.block(f"local function run({self.PARAMETERS}, n)"):
            with self.block("local function go(q, s)"):
                self.add("if q > n then return s end")
                self.add("local v = q % 41 == 0 and 0.5 or v")
                self.add(f"return go(q + 1, s + body({self.PARAMETERS}, q))")
            self.add("return go(1, 0)")

    def local_table(self):
        """One handle is a table the loop itself makes now and then."""
        with self.block(f"local function run({self.PARAMETERS}, n)"):
            self.add("local s, b = 0, nil")
            with self.block("for q = 1, n do"):
                self.add("if not b then b = make(5) end")
                self.add("local v = q > n - 5 and 1.5 or v")
                self.add(f"s = s + b.x + body({self.PARAMETERS}, q)")
                self.add("if q % 50 == 0 then b = nil end")
            self.add("return s")

    def type_change(self):
        """A value that is an integer at the first entry and a float after it."""
        with self.block(f"local function run({self.PARAMETERS}, n)"):
            self.add("local s, q, x = 0, 1, 1")
            with self.block("while q <= n do"):
                self.add("a[i] = x")
                self.add("x = x + 0.5")
                self.add(f"s = s + (a[j] or 0) + x + body({self.PARAMETERS}, q)")
                self.add("q = q + 1")
            self.add("return s")

    def arguments(self, distinct):
        key = ["'x'", "'y'", "'z'"]
        if distinct:
            return f"A, B, C, {', '.join(self.r.sample(key, 2))}, 1, 3, 4, 11, 12"
        return ", ".join([
            "A", self.r.choice("AB"), self.r.choice("ABCCC"), self.r.choice(key), self.r.choice(key),
            str(self.r.randrange(1, 5)), str(self.r.randrange(1, 5)), self.r.choice(["2", "4", "1.0", "3.0"]),
            self.r.choice(["11", "11.5", "9", "-0.0"]), self.r.choice(["12", "2.5"])])

    def calls(self):
        self.add("local A, B, C = make(0), make(10), make(20)")
        phases = [f"print(pcall(run, {self.arguments(True)}, 150))"]
        for _ in range(self.r.randrange(4, 8)):
            if self.chance(.25):
                phases.append("A, B, C = make(1), make(2), make(3)")
            phases.append(f"print(pcall(run, {self.arguments(self.chance(.15))}, {self.r.choice([3, 70, 130])}))")
            phases.append("show(A) show(B) show(C)")
        # Two names for one cell or one grid, from some later call on.
        if self.cells:
            phases.insert(self.r.randrange(1, len(phases)), "get2, set2 = get1, set1")
        if self.grid:
            phases.insert(self.r.randrange(1, len(phases)), "h = g")
        phases.insert(self.r.randrange(1, len(phases)), "rare = 40")
        for phase in phases:
            self.add(phase)
        if self.grid:
            self.grid_rows()
        self.add("print(tostring({}))")

    def grid_rows(self):
        """Read whole rows of tables that are still grids and alias/mutate them."""
        n_grids = self.r.choice([120, 180])
        row_k = self.r.choice([1, 2, 3])
        precise_body = self.chance(.5)
        with self.block("do"):
            self.add("local gs, rows, sink = {}, {}, {}")
            self.add(f"for idx = 1, {n_grids} do gs[idx] = {{ {{ 1, 2, 3 }}, {{ 4, idx, 6 }}, {{ 7, 8, 9 }} }} gs[idx][1][2] = idx end")
            self.add("local last")
            with self.block(f"for idx = 1, {n_grids} do"):
                self.add("local gt = gs[idx]")
                if precise_body:
                    self.add("local scratch = { idx } sink[1] = scratch")
                self.add(f"local row = gt[{row_k}]")
                self.add("rows[idx] = row")
                self.add("last = row")
            self.add("local rlen_sum, glen_sum, eq_cnt, miss_cnt = 0, 0, 0, 0")
            with self.block(f"for idx = 1, {n_grids} do"):
                self.add("local gt = gs[idx]")
                self.add("local row = rows[idx]")
                self.add(f"if gt[{row_k}] == row then eq_cnt = eq_cnt + 1 end")
                self.add("rlen_sum = rlen_sum + #row")
                self.add("glen_sum = glen_sum + #gt")
                self.add("if idx % 29 == 0 and gt[9] == nil then miss_cnt = miss_cnt + 1 end")
                self.add("row[2] = row[2] + 3")
                self.add(f"gt[{row_k}][3] = gt[{row_k}][3] + idx")
                if self.chance(.5):
                    self.add("if idx % 37 == 0 then setmetatable(row, { __index = function(_, k) return k * 11 end }) end")
                if self.chance(.5):
                    self.add("if idx % 41 == 0 then setmetatable(gt, { __index = function(_, k) return k * 13 end }) end")
            self.add(f"local tail_ref = gs[{n_grids}][{row_k}]")
            self.add("last[2] = 77")
            self.add(f"print(tail_ref[2], last[2], last[3], tail_ref == last, rlen_sum, glen_sum, eq_cnt, miss_cnt)")
            self.add("tail_ref[2] = 5")
            self.add(f"print(last[2], gs[{n_grids}][{row_k}][2], last[9] or -1, gs[{n_grids}][9] or -2)")
            # Mixed plain + still-grid absent read / rawget / ipairs EOF: tier 0
            # deflates the grid, shifting subsequent tostring({}) object ids.
            probe_kind = self.r.choice(["field", "index", "rawget_str", "rawget_int", "ipairs_eof"])
            self.add("local dg = { { 1, 2, 3 }, { 4, 5, 6 }, { 7, 8, 9 } } dg[1][2] = 2")
            self.add("local plain, xs = {}, {}")
            self.add("for idx = 1, 80 do xs[idx] = plain end")
            self.add("xs[81] = dg")
            if probe_kind == "ipairs_eof":
                self.add("local it = ipairs(plain)")
            self.add("local abs_cnt = 0")
            with self.block("for idx = 1, 81 do"):
                if probe_kind == "field":
                    self.add("if xs[idx].missing == nil then abs_cnt = abs_cnt + 1 end")
                elif probe_kind == "index":
                    self.add("if xs[idx][9] == nil then abs_cnt = abs_cnt + 1 end")
                elif probe_kind == "rawget_str":
                    self.add('if rawget(xs[idx], "missing") == nil then abs_cnt = abs_cnt + 1 end')
                elif probe_kind == "rawget_int":
                    self.add("if rawget(xs[idx], 9) == nil then abs_cnt = abs_cnt + 1 end")
                else:
                    self.add("if it(xs[idx], 9) == nil then abs_cnt = abs_cnt + 1 end")
            self.add("print(abs_cnt, tostring({}))")


class Closures(Program):
    """Closure factory returning closed, open-here and foreign-coroutine upvalues."""

    def build(self):
        self.add("local keep = {}")
        self.add("local function mk_closed(init)")
        self.add("  local y = init")
        self.add("  return function(d) y = y + d return y end")
        self.add("end")
        self.add("local function mk_foreign(init)")
        self.add("  local h")
        self.add("  local co = coroutine.wrap(function()")
        self.add("    local y = init")
        self.add("    h = function(d) y = y + d return y end")
        self.add("    while true do")
        self.add("      coroutine.yield()")
        self.add("    end")
        self.add("  end)")
        self.add("  co()")
        self.add("  keep[#keep + 1] = co")
        self.add("  return h, co")
        self.add("end")
        self.add("local function mk_ro_closed(v) return function() return v end end")
        self.add("local function mk_ro_foreign(v)")
        self.add("  local h")
        self.add("  local co = coroutine.wrap(function()")
        self.add("    local y = v")
        self.add("    h = function() return y end")
        self.add("    while true do coroutine.yield() end")
        self.add("  end)")
        self.add("  co()")
        self.add("  keep[#keep + 1] = co")
        self.add("  return h, co")
        self.add("end")
        self.add("local c1 = mk_closed(0)")
        self.add("local f1, co1 = mk_foreign(0)")
        self.add("local rc1 = mk_ro_closed(3)")
        self.add("local rf1, rco1 = mk_ro_foreign(5)")

        mutate_local = self.chance(.85)
        ro_only = self.chance(.65)
        with_glue = self.chance(.4)
        in_pcall = self.chance(.3)
        in_co = self.chance(.3)
        ro_first = self.chance(.75)
        hoist_callee = self.chance(.75)

        if with_glue:
            self.add("local function sumloop(n) local s = 0 for j = 1, n do s = s + j end return s end")
            self.add("local function leaf(fn, d) return fn(d) end")

        with self.block("local function run(ext, ro_ext, n, flip, yield_early)"):
            self.add("local x = 0")
            self.add("local rx = 7")
            self.add("local function inc(d) x = x + d return x end")
            self.add("local function rget() return rx end")
            self.add("if yield_early then coroutine.yield(inc, rget) end")
            if hoist_callee:
                self.add("local h = ext or inc")
                self.add("local rh = ro_ext or rget")
            self.add("local s = 0")
            with self.block("for i = 1, n do"):
                if mutate_local or ro_only:
                    self.add("x = x + i")
                    if ro_only:
                        self.add("rx = rx + 1")
                    else:
                        self.add("rx = rx + (i % 5)")
                if hoist_callee:
                    self.add("if flip and i > flip then h = inc rh = rget end")
                else:
                    self.add("local h = (flip and i > flip) and inc or (ext or inc)")
                    self.add("local rh = (flip and i > flip) and rget or (ro_ext or rget)")
                if ro_only:
                    if in_pcall:
                        self.add("local _, b = pcall(rh)")
                    else:
                        self.add("local b = rh()")
                    if with_glue:
                        self.add("s = (s + leaf(rh, 0) + sumloop(4) + b) % 1000003")
                    else:
                        self.add("s = (s + b) % 1000003")
                else:
                    if ro_first:
                        if in_pcall:
                            self.add("local _, b = pcall(rh)")
                            self.add("local _, a = pcall(h, 1)")
                        else:
                            self.add("local b = rh()")
                            self.add("local a = h(1)")
                    else:
                        if in_pcall:
                            self.add("local _, a = pcall(h, 1)")
                            self.add("local _, b = pcall(rh)")
                        else:
                            self.add("local a = h(1)")
                            self.add("local b = rh()")
                    if with_glue:
                        self.add("s = (s + leaf(h, 1) + sumloop(4) + a + b) % 1000003")
                    else:
                        self.add("s = (s + a + b) % 1000003")
            self.add("return (s + x + rx) % 1000003, inc, rget")

        # Same-proto closed and foreign-open closures captured from `run` itself.
        self.add("local _, same_c, same_rc = run(nil, nil, 3, nil, false)")
        self.add("local same_co = coroutine.wrap(function() run(nil, nil, 1, nil, true) end)")
        self.add("local same_f, same_rf = same_co()")
        self.add("keep[#keep + 1] = same_co")

        # Build sequence of closure kinds in randomized order.
        # Sometimes test same-proto closed/foreign before open so root traces
        # hit snapshot `.callee_upvalue` directly before open cells arrive.
        if self.chance(.5):
            first = self.r.choice(["same_closed", "same_foreign"])
            rest = [m for m in ["closed", "same_closed", "foreign", "same_foreign"] if m != first]
            self.r.shuffle(rest)
            modes = [first, "open"] + rest
        else:
            modes = ["closed", "same_closed", "foreign", "same_foreign", "open"]
            self.r.shuffle(modes)
            if self.chance(.5):
                modes.append("open")
        self.add("local total = 0")
        args_map = {
            "closed": "c1, rc1",
            "same_closed": "same_c, same_rc",
            "foreign": "f1, rf1",
            "same_foreign": "same_f, same_rf",
            "open": "nil, nil",
        }
        for idx, m in enumerate(modes):
            laps = self.r.choice([120, 200]) if m in ("same_closed", "same_foreign", "open") else self.r.choice([20, 120, 200])
            flip = "nil" if self.chance(.75) else str(laps // 2)
            arg = args_map[m]
            reps = self.r.choice([4, 6]) if m in ("same_closed", "same_foreign", "open") else self.r.choice([3, 5])
            if in_co and idx == len(modes) - 1:
                self.add(f"local rco = coroutine.wrap(function() local acc = 0 for k = 1, {reps} do local v = run({arg}, {laps}, {flip}, false) acc = (acc + v) % 1000003 end return acc end)")
                self.add("total = (total + rco()) % 1000003")
            else:
                self.add(f"for k = 1, {reps} do local v = run({arg}, {laps}, {flip}, false) total = (total + v) % 1000003 end")
            if m == "foreign" and self.chance(.4):
                self.add("co1() rco1()")
        # Rotate and reassign same-proto callbacks in loop-carried slots:
        # covers `.callee_upvalue` (read-only closed/nested), `.upvalue_slot_alias`
        # (open-here vs outer-activation alias), and `.upvalue_cell` (mutable closed).
        rot_kind = self.r.choice(["ro_swap", "ro_nested", "ro_return", "slot_alias", "mutable_cell", "all"])
        rot_n = self.r.choice([120, 180, 250])
        self.add("local rot_sum = 0")
        if rot_kind in ("ro_swap", "all"):
            self.add("local function mk_add(k) return function(x) return x + k end end")
            self.add("local rf_a, rf_b, rf_inv = mk_add(1), mk_add(100), mk_add(7)")
            self.add("local r3 = mk_add(13)")
            with self.block(f"for i = 1, {rot_n} do"):
                self.add("rot_sum = (rot_sum + rf_a(i) + rf_inv(1)) % 1000003")
                if self.chance(.5):
                    self.add("rf_a, rf_b = rf_b, rf_a")
                else:
                    self.add("rf_a, rf_b, r3 = rf_b, r3, rf_a")
        if rot_kind in ("ro_nested", "all"):
            self.add("local function mk_nest(k) local function inn(x) return x + k end return function(x) return inn(x) end end")
            self.add("local nf_a, nf_b = mk_nest(2), mk_nest(50)")
            with self.block(f"for i = 1, {rot_n} do"):
                self.add("rot_sum = (rot_sum + nf_a(i)) % 1000003")
                self.add("nf_a, nf_b = nf_b, nf_a")
        if rot_kind in ("ro_return", "all"):
            self.add("local function mk_step(k) local nxt; local function fn(x) return x + k, nxt end return fn, function(p) nxt = p end end")
            self.add("local sf_a, set_a = mk_step(3)")
            self.add("local sf_b, set_b = mk_step(40)")
            self.add("set_a(sf_b) set_b(sf_a)")
            with self.block(f"for i = 1, {rot_n} do"):
                self.add("local dv; dv, sf_a = sf_a(i)")
                self.add("rot_sum = (rot_sum + dv) % 1000003")
        if rot_kind in ("slot_alias", "all"):
            with self.block("local function rot_alias(other)"):
                self.add("local a = 10")
                self.add("local function rd() return a end")
                self.add("if other == nil then return rot_alias(rd) end")
                self.add("local fa, fb = rd, other")
                self.add("local acc = 0")
                with self.block(f"for i = 1, {rot_n} do"):
                    self.add("acc = (acc + fa()) % 1000003")
                    self.add("a = i")
                    self.add("fa, fb = fb, fa")
                self.add("return acc")
            self.add("rot_sum = (rot_sum + rot_alias(nil)) % 1000003")
        if rot_kind in ("mutable_cell", "all"):
            self.add("local mc_a, mc_b = mk_closed(0), mk_closed(5)")
            with self.block(f"for i = 1, {rot_n} do"):
                self.add("rot_sum = (rot_sum + mc_a(1)) % 1000003")
                self.add("mc_a, mc_b = mc_b, mc_a")
            self.add("rot_sum = (rot_sum + mc_a(0) * 17 + mc_b(0) * 31) % 1000003")
        self.add("print(total, c1(0), f1(0), same_rc(), rot_sum)")


class Long(Program):
    """Long loop bodies that stress default snapshot and record budgets.

    Bodies vary live local fanout, chain length, branches, metamethods,
    `<close>` bindings, and sunk table stores while keeping total iterations
    small so seeds hit default `SnapshotLimit` (`max_slots` / `max_records`)
    and `maxrecord` (`too_long`) with bounded run time.
    """

    def build(self):
        self.add(
            "local rec = { c = 0, n = 0, x = 1, y = 2.5, f1 = 0, f2 = 0, f3 = 0, "
            "f4 = 0, f5 = 0, f6 = 0, f7 = 0, f8 = 0, f9 = 0, f10 = 0, f11 = 0, f12 = 0 }"
        )
        self.add("local arr = {} for i = 1, 64 do arr[i] = i end")
        # Keep __add pure on `cfg` when chosen so loop-invariant hoisting can
        # collapse hoisted snapshots and leave post-limit exits snapshotless.
        pure_add = self.chance(.75)
        add_body = "return 10" if pure_add else "return t.v + n"
        self.add(
            "local cfg = setmetatable({ v = 3, hits = 0 }, { "
            f"__add = function(t, n) {add_body} end, "
            "__index = function(t, k) return (type(k) == 'number' and k or 1) * 2 end, "
            "__lt = function(a, b) rec.x = rec.x + 1 return rec.n < 75 end, "
            "__close = function(t) end })"
        )
        self.add("local cfgb = setmetatable({ v = 1, hits = 0 }, getmetatable(cfg))")
        if self.chance(.5):
            self.add("local function hstep(a, b) if a % 7 == 0 then return b + 2 end return b + 1 end")
            has_helper = True
        else:
            has_helper = False

        # Warm helper loop ensures the program enters traces cleanly even when
        # the primary body hits `too_long` (`maxrecord = 2000`).
        self.add("local function warm_up(n) local s = 0 for k = 1, n do s = (s + arr[k % 64 + 1]) % 100003 end return s end")
        self.add("local warm = warm_up(120)")

        regime = self.r.choice(["slots", "slots", "slots_close", "too_long", "medium"])
        if regime in ("slots", "slots_close"):
            n_live = self.r.randrange(205, 232)
            chain_len = self.r.randrange(295, 410)
        elif regime == "too_long":
            n_live = self.r.randrange(24, 65)
            chain_len = self.r.randrange(2050, 2400)
        else:
            n_live = self.r.randrange(60, 140)
            chain_len = self.r.randrange(100, 240)

        rounds = self.r.choice([140, 180, 220])
        inner = self.r.choice([2, 3, 4])
        n_sunk = self.r.randrange(9, 13)
        use_lt = regime == "slots_close" or self.chance(.4)
        use_close = regime == "slots_close" or self.chance(.25)
        use_while = self.chance(.15)
        bump_n = self.chance(.5)
        mod_d = self.r.choice([3, 5, 7])
        thresh = self.r.choice([600, 1000, 1500])

        with self.block("local function run(cfg, cfgb, rec)"):
            self.add("local cnt = 0")
            with self.block(f"for r = 1, {rounds} do"):
                with self.block(f"if r < {thresh} then"):
                    loop_head = f"local j = 0 while j < {inner} do j = j + 1" if use_while else f"for j = 1, {inner} do"
                    with self.block(loop_head):
                        if pure_add or self.chance(.7):
                            self.add("local x0 = cfg + 1")
                        else:
                            self.add("local x0 = arr[1] + 1")
                        for k in range(1, n_live):
                            step_k = "1" if pure_add else self.r.choice(["1", "1", "2"])
                            self.add(f"local x{k} = x{k - 1} + {step_k}")
                        self.add("local y = x0")
                        step_kind = self.r.choice(["inc", "inc", "mixed", "guarded"])
                        for m in range(chain_len):
                            if step_kind == "inc":
                                self.add("y = y + 1")
                            elif step_kind == "guarded" and m % 12 == 0:
                                self.add(f"if y % {self.r.choice([2, 3, 5])} == 0 then y = y + 2 else y = y + 1 end")
                            elif step_kind == "mixed" and m % 17 == 0 and has_helper:
                                self.add("y = hstep(y, y)")
                            else:
                                self.add(f"y = y + {self.r.choice(['1', '1', '2'])}")
                        self.add("if j < 0 then")
                        self.add("  cnt = cnt + y")
                        for base in range(0, n_live, 30):
                            chunk = " + ".join(f"x{k}" for k in range(base, min(base + 30, n_live)))
                            self.add(f"  cnt = cnt + {chunk}")
                        self.add("end")
                        if use_close:
                            self.add("do local c <close> = cfg end")
                        self.add(f"local rem = (rec.n + j) % {mod_d}")
                        if use_lt:
                            self.add("if rem < 10 and cfg < cfgb then cnt = cnt + 1 end")
                        else:
                            self.add("if rem < 10 and rec.n < 75 then cnt = cnt + 1 end")
                        if bump_n:
                            self.add("rec.n = rec.n + 1")
                        self.add("local c0 = rec.c + 1 + (rem - rem)")
                        for s_idx in range(1, n_sunk + 1):
                            self.add(f"local v{s_idx} = c0 + {s_idx}")
                        self.add("rec.c = v1")
                        for s_idx in range(1, n_sunk + 1):
                            self.add(f"rec.f{s_idx} = v{s_idx}")
            self.add(
                "return rec.c, rec.f1, rec.f2, rec.f3, rec.f4, rec.f5, rec.f6, "
                "rec.f7, rec.f8, rec.f9, rec.f10, rec.f11, rec.f12, cnt"
            )
        self.add("print(run(cfg, cfgb, rec), warm, cfg.hits, cfgb.hits)")


class Strings(Program):
    """String builtins and table-returning string ops in loop-carried slots."""

    def build(self):
        words = [
            "hi", "abc", "hello", "abcdefgh", "mahina", "xyz123",
            "AbCdEf", "foo_bar", "a1b2c3", "quux",
        ]
        seps = ["", "-", ":", ","]
        w0 = self.r.choice(words)
        w1 = self.r.choice(words)
        w2 = self.r.choice(words)
        sep = self.r.choice(seps)
        outer = self.r.choice([120, 160, 200])
        inner = self.r.choice([3, 4, 5, 6])
        mode = self.r.choice([
            "carry_encode", "carry_encode", "carry_encode_decode",
            "carry_decode", "carry_mixed",
        ])
        use_gsub = self.chance(.6)
        use_fmt = self.chance(.5)
        use_tconcat = self.chance(.5)
        use_rep = self.chance(.4)
        use_char = self.chance(.4)
        consumer = self.r.choice(["len", "len", "sub_len", "rev_len", "upper_len"])

        self.add(f'local repl_tbl = {{ a = "A", b = "B", e = "E", h = "H", x = "X" }}')
        self.add(f'local parts = {{ "{w0}", "{w1}", "{w2}" }}')

        with self.block("local function step_str(init_v, s, k)"):
            self.add("local cur = init_v")
            self.add("local acc = 0")
            with self.block(f"for i = 1, {inner} do"):
                if mode == "carry_encode":
                    if consumer == "len":
                        self.add("acc = acc + #cur")
                    elif consumer == "sub_len":
                        self.add("acc = acc + #cur")
                        self.add('if type(cur) == "string" then acc = acc + #string.sub(cur, 1, 2) end')
                    elif consumer == "rev_len":
                        self.add("acc = acc + #cur")
                        self.add('if type(cur) == "string" then acc = acc + #string.reverse(cur) end')
                    else:
                        self.add("acc = acc + #cur")
                        self.add('if type(cur) == "string" then acc = acc + #string.upper(cur) end')
                    self.add(f'cur = string.encode("{w1}")')
                elif mode == "carry_encode_decode":
                    self.add("acc = acc + #cur")
                    self.add('if type(cur) == "string" then')
                    self.add("  cur = string.encode(cur)")
                    self.add("else")
                    self.add("  cur = string.decode(cur)")
                    self.add("end")
                elif mode == "carry_decode":
                    self.add("acc = acc + #cur")
                    self.add('if type(cur) == "table" then')
                    self.add("  cur = string.decode(cur)")
                    self.add("else")
                    self.add(f'  cur = string.encode("{w2}")')
                    self.add("end")
                else:
                    self.add("acc = acc + #cur")
                    self.add("if i == 1 then")
                    self.add(f'  cur = string.encode("{w1}")')
                    self.add("else")
                    self.add(f'  cur = string.lower("{w2}")')
                    self.add("end")
                if use_gsub:
                    self.add('local g1 = string.gsub(s, "%a", repl_tbl)')
                    self.add("acc = acc + #g1")
                if use_fmt:
                    self.add('local f1 = string.format("%s:%d", s, i)')
                    self.add("acc = acc + #f1")
                if use_tconcat:
                    self.add(f'local tc = table.concat(parts, "{sep}")')
                    self.add("acc = acc + #tc")
                if use_rep:
                    self.add("acc = acc + #string.rep(s, 2)")
                if use_char:
                    self.add("acc = acc + #string.char(65 + (k % 26))")
            self.add("return acc")

        self.add("local tot = 0")
        with self.block(f"for k = 1, {outer} do"):
            if mode == "carry_decode":
                self.add(f'local init_v = string.encode("{w0}")')
                self.add(f'tot = tot + step_str(init_v, "{w0}", k)')
            else:
                self.add(f'tot = tot + step_str("{w0}", "{w0}", k)')
        self.add("print(tot)")


class Aliases(Program):
    """Fresh tables (`tnew`, `tclone`, `sencode`) mutated through aliases
    (`table.freeze`, `setmetatable` with `__newindex`/`__index`) after trace
    recording.

    Catches stale fresh-table guard elision and stale alias facts across both
    direct stores, `rawset`, and `table.*` mutators, while printing final state
    and a fresh object ID (`tostring({})`).
    """

    def build(self):
        origin = self.r.choice(["tnew_empty", "tnew_list", "tclone_plain", "tclone_meta", "sencode"])
        escape = self.r.choice(["bucket_array", "bucket_hash", "nested_ctor"])
        mutation = self.r.choice(["freeze", "setmt_newindex", "setmt_index"])
        op = self.r.choice(["tset_arr", "tset_hash", "rawset", "tinsert", "tremove", "tsort"])
        trigger = self.r.randint(130, 170)
        iters = trigger + self.r.randint(25, 60)
        control = self.r.choice([True, False])

        self.add("local hits = 0")
        self.add("local mt_ni = { __newindex = function(t, k, v) hits = hits + 1 rawset(t, k, (v or 0) + 10) end }")
        self.add("local mt_idx = { __index = function(t, k) hits = hits + 1 return 77 end }")
        self.add("local out = { last = 0, acc = 0 }")

        # Keep loop locals inside `run()` (no mutable upvalues) and wrap the whole
        # loop in `pcall(run)` so tnew/escape/freeze/store stay in ONE traced loop.
        with self.block("local function run()"):
            self.add("local src = { 3, 1, 2 }")
            self.add("local mt_plain = {}")
            self.add("local src_m = setmetatable({ 3, 1, 2 }, mt_plain)")
            self.add("local k = {}")
            self.add(f"for i = 1, {iters} do k[i] = 1 end")
            if self.r.choice([True, False]):
                self.add(f"k[{trigger}] = 2")
            else:
                self.add(f"for i = {trigger}, {iters}, {self.r.choice([1, 2, 3])} do k[i] = 2 end")
            if escape == "bucket_array":
                self.add("local b = { {} }")
            elif escape == "bucket_hash":
                self.add("local b = { a = {} }")
                self.add(f"local fk = {{}} for i = 1, {iters} do fk[i] = (k[i] == 1) and 'a' or 'b' end")
            self.add("local acc = 0")
            with self.block(f"for i = 1, {iters} do"):
                if origin == "tnew_empty":
                    self.add("local t = {}")
                elif origin == "tnew_list":
                    self.add("local t = { 3, 1, 2 }")
                elif origin == "tclone_plain":
                    self.add("local t = table.clone(src)")
                elif origin == "tclone_meta":
                    self.add("local t = table.clone(src_m)")
                else:
                    self.add('local t = string.encode("cba")')

                if control:
                    self.add("local unescaped = { i, i + 1 }")
                    self.add("local decoy = {}")
                    self.add("table.freeze(decoy)")
                    self.add("unescaped[3] = i + 2")
                    self.add("acc = acc + unescaped[3]")

                if escape == "bucket_array":
                    self.add("b[2] = t")
                    self.add("local u = b[k[i]]")
                elif escape == "bucket_hash":
                    self.add("b.b = t")
                    self.add("local u = b[fk[i]]")
                else:
                    self.add("local pair = { {}, t }")
                    self.add("local u = pair[k[i]]")

                if mutation == "freeze":
                    self.add("table.freeze(u)")
                elif mutation == "setmt_newindex":
                    self.add("setmetatable(u, mt_ni)")
                else:
                    self.add("setmetatable(u, mt_idx)")

                if op == "tset_arr":
                    self.add("t[5] = 99")
                    self.add("acc = acc + t[5]")
                elif op == "tset_hash":
                    self.add("t.extra = 99")
                    self.add("acc = acc + t.extra")
                elif op == "rawset":
                    self.add("rawset(t, 5, 99)")
                    self.add("acc = acc + rawget(t, 5)")
                elif op == "tinsert":
                    self.add("table.insert(t, 99)")
                    self.add("acc = acc + #t")
                elif op == "tremove":
                    self.add("table.remove(t)")
                    self.add("acc = acc + #t")
                else:
                    self.add("table.sort(t)")
                    self.add("acc = acc + #t")

                if mutation == "setmt_index":
                    self.add("acc = acc + (t.missing or 0)")
                self.add("out.last = i")
                self.add("out.acc = acc")
                if escape == "bucket_array":
                    self.add("b[1] = {}")
                elif escape == "bucket_hash":
                    self.add("b.a = {}")
        self.add("local ok = pcall(run)")
        self.add("print(ok, out.last, hits, out.acc, tostring({}))")


SHAPES = {
    "general": lambda rng: General(rng, "ppcmeeoooLLLL"),
    "frames": lambda rng: General(rng, "peeeoooo"),
    "glue": Glue,
    "multret": Multret,
    "memory": Memory,
    "closures": Closures,
    "long": Long,
    "strings": Strings,
    "aliases": Aliases,
}


def generate(shape, seed):
    """The program for (shape, seed). The same pair always gives the same text."""
    return SHAPES[shape](random.Random(f"{shape}/{seed}")).source()


def variants(shape, seed):
    """Tiering settings beyond the defaults, picked by the seed."""
    rng = random.Random(f"{shape}/{seed}/variants")
    jit = R.TIERS["jit"]
    return {
        "trace-hot": [*R.TIERS["trace"], "--trace-hotguard", "3"],
        "jit-tuned": [*jit, "--trace-silent-budget", str(rng.choice([1, 2, 3, 7, 50])),
                      "--trace-hotguard", str(rng.choice([2, 5, 10]))],
        "jit-no-lane": [*jit, "--jit-no-loop-lane"],
        "trace-budget": [*R.TIERS["trace"],
                         "--trace-max-records", str(rng.choice([2, 4, 6, 8, 10, 12, 16, 24, 32]))],
        "jit-budget": [*jit,
                       "--trace-max-records", str(rng.choice([3, 5, 7, 9, 13, 18, 26, 36])),
                       "--trace-max-slots", str(rng.choice([32, 64, 128, 512, 65536]))],
        "jit-limits": [*jit,
                       "--trace-max-depth", str(rng.choice([1, 2, 3])),
                       "--trace-max-length", str(rng.choice([40, 80, 160, 320])),
                       "--trace-max-slots", str(rng.choice([16, 32, 64, 256]))],
    }


def limit_flags_from_args(args):
    """CLI limit switches passed through to every traced run."""
    flags = []
    for attr, flag in (
        ("trace_max_records", "--trace-max-records"),
        ("trace_max_slots", "--trace-max-slots"),
        ("trace_max_depth", "--trace-max-depth"),
        ("trace_max_length", "--trace-max-length"),
    ):
        value = getattr(args, attr, None)
        if value is not None:
            flags.extend([flag, str(value)])
    return flags


def normalize_keyframe(raw):
    """Zero vm_state.safepoint_seq (the only tier-dependent SnapshotFile field).

    CLI runs have empty host_roots (12 zero bytes) and host_entry (1 zero byte)
    followed backwards by 33 fixed VmState tail bytes and the 8-byte u64
    safepoint_seq, so safepoint_seq sits at raw[-54:-46].
    """
    if len(raw) < 58 or raw[-13:] != b"\x00" * 13:
        return raw
    return raw[:-54] + (b"\x00" * 8) + raw[-46:]


def read_keyframe_digest(kf_path):
    """Read, normalize, hash, and delete a keyframe file; None if not written."""
    if not kf_path or not os.path.exists(kf_path):
        return None
    try:
        with open(kf_path, "rb") as fh:
            raw = fh.read()
    finally:
        try:
            os.remove(kf_path)
        except OSError:
            pass
    return hashlib.sha256(normalize_keyframe(raw)).hexdigest()


def run_program(mahina, flags, path, timeout):
    """(exit code, stdout, stderr); the exit code is "timeout" if it hung."""
    try:
        p = subprocess.run([mahina, *flags, path], capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return "timeout", b"", b""
    return p.returncode, p.stdout, p.stderr


def run_with_keyframe(mahina, flags, path, timeout, kf_path):
    """Run one mode, optionally capturing and hashing its final keyframe."""
    run_flags = [*flags, "--emit-keyframe", kf_path] if kf_path else flags
    res = run_program(mahina, run_flags, path, timeout)
    digest = read_keyframe_digest(kf_path) if res[0] == 0 else None
    if res[0] != 0 and kf_path and os.path.exists(kf_path):
        try:
            os.remove(kf_path)
        except OSError:
            pass
    return res, digest


def check(shape, seed, binaries, out, with_variants, timeout, limit_flags=(), check_keyframes=True):
    """Run one program everywhere. Returns (path, tier 0's result, differences)."""
    path = os.path.join(out, f"{shape}-{seed}.lua")
    with open(path, "w") as fh:
        fh.write(generate(shape, seed))
    modes = dict(R.TIERS)
    if with_variants:
        modes.update(variants(shape, seed))
    kf_base = os.path.join(out, f".{shape}-{seed}") if check_keyframes else None
    want, want_kf = run_with_keyframe(
        binaries[0], modes["t0"], path, timeout, f"{kf_base}-0-t0.kf" if kf_base else None)
    differences = []
    for n, binary in enumerate(binaries):
        for mode, flags in modes.items():
            if n == 0 and mode == "t0":
                continue
            run_flags = flags if mode == "t0" else [*flags, *limit_flags]
            kf_path = f"{kf_base}-{n}-{mode}.kf" if kf_base else None
            got, got_kf = run_with_keyframe(binary, run_flags, path, timeout, kf_path)
            # A program that raises must raise the same error everywhere. The
            # stderr of one that succeeds may carry diagnostics.
            same = got == want if want[0] != 0 else got[:2] == want[:2]
            if same and want[0] == 0 and check_keyframes and got_kf != want_kf:
                same = False
                got = (got[0], got[1], f"keyframe differs: t0={want_kf} got={got_kf}".encode())
            if not same:
                differences.append((binary, mode, got))
    # A program tier 0 can't finish in time has nothing to compare against.
    if not differences and want[0] != "timeout":
        os.remove(path)
    return path, want, differences


def seed_range(text):
    first, dash, last = text.partition("-")
    try:
        lo = int(first)
        hi = int(last) if dash else lo
    except ValueError:
        raise argparse.ArgumentTypeError(f"{text!r} is not SEED or FIRST-LAST") from None
    if hi < lo:
        raise argparse.ArgumentTypeError(f"{text!r} is an empty range")
    return range(lo, hi + 1)


def describe(result):
    rc, stdout, stderr = result
    text = f"exit {rc}, stdout {stdout[:200]!r}"
    if stderr and (rc != 0 or stderr.startswith(b"keyframe differs:")):
        text += "\n        " + stderr.decode(errors="replace")[:600].strip().replace("\n", "\n        ")
    return text


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 epilog="shapes: " + ", ".join(SHAPES))
    ap.add_argument("seeds", nargs="?", type=seed_range, default=seed_range("0-199"),
                    metavar="FIRST-LAST", help="seeds to run, both ends included (default 0-199)")
    ap.add_argument("--shape", action="append", choices=list(SHAPES),
                    help="only programs of this shape (repeatable; default: every shape)")
    ap.add_argument("--mahina", default=os.environ.get("MAHINA", DEFAULT_MAHINA))
    ap.add_argument("--also-mahina", action="append", default=[], metavar="BIN",
                    help="another binary that must agree (repeatable; use it for a Debug build)")
    ap.add_argument("--variants", action="store_true",
                    help="also run extra tiering and small recorder-limit settings, picked by the seed")
    ap.add_argument("--trace-max-records", type=int, metavar="N",
                    help="override snapshot max_records for traced runs")
    ap.add_argument("--trace-max-slots", type=int, metavar="N",
                    help="override snapshot max_slots for traced runs")
    ap.add_argument("--trace-max-depth", type=int, metavar="N",
                    help="override snapshot max_depth for traced runs")
    ap.add_argument("--trace-max-length", type=int, metavar="N",
                    help="override max trace IR length for traced runs")
    ap.add_argument("--out", default=DEFAULT_OUT, help="where programs that differ are kept")
    ap.add_argument("--timeout", type=float, default=120, help="seconds before a run counts as hung")
    ap.add_argument("--jobs", type=int, default=max(1, (os.cpu_count() or 4) // 2))
    ap.add_argument("--show", action="store_true", help="print the programs and run nothing")
    args = ap.parse_args()
    shapes = args.shape or list(SHAPES)
    limit_flags = limit_flags_from_args(args)

    if args.show:
        for seed in args.seeds:
            for shape in shapes:
                print(f"-- {shape} {seed}\n{generate(shape, seed)}", end="")
        return 0

    binaries = [os.path.abspath(p) for p in [args.mahina, *args.also_mahina]]
    for path in binaries:
        if not os.path.exists(path):
            sys.exit(f"mahina binary not found at {path}\n"
                     f"  build it: zig build -Doptimize=ReleaseFast")
    os.makedirs(args.out, exist_ok=True)

    ran = differing = raised = unfinished = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        # A shape at a time, and a bounded number of programs queued.
        for shape in shapes:
            for start in range(args.seeds.start, args.seeds.stop, 256):
                chunk = range(start, min(start + 256, args.seeds.stop))
                results = pool.map(lambda s: check(shape, s, binaries, args.out, args.variants, args.timeout, limit_flags), chunk)
                for seed, (path, want, differences) in zip(chunk, results):
                    ran += 1
                    raised += want[0] not in (0, "timeout")
                    if want[0] == "timeout":
                        unfinished += 1
                        print(f"UNFINISHED {shape} seed {seed}: tier 0 ran out of time, kept {path}", flush=True)
                    if differences:
                        differing += 1
                        print(f"DIFF {shape} seed {seed}, kept {path}", flush=True)
                        print(f"    t0: {describe(want)}", flush=True)
                        for binary, mode, got in differences:
                            print(f"    {mode} ({os.path.relpath(binary, ROOT)}): {describe(got)}", flush=True)
    modes = len(R.TIERS) + (len(variants("", 0)) if args.variants else 0)
    print(f"fuzz {'FAILED' if differing or unfinished else 'ok'}: {ran} programs ({', '.join(shapes)}) "
          f"x {modes} modes x {len(binaries)} binaries, {differing} differ, "
          f"{unfinished} unfinished, {raised} end in a runtime error")
    return 1 if differing or unfinished else 0


if __name__ == "__main__":
    sys.exit(main())
