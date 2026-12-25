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
import time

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


class Mutate(Program):
    """Loops that warm up and mutate an assumed property late, often through an alias."""

    PROPS = (
        "value_type",
        "table_lane",
        "grid_state",
        "frozen",
        "metatable",
        "hash_key",
        "table_len",
        "closure_id",
        "coroutine",
        "string_table",
        "pcall_error",
        "compound",
        "dual_mutate",
        "inlined_nest",
    )

    ALIASES = ("direct", "local_alias", "table_field", "upvalue", "handler", "callee")

    def pick_switch(self, inlined_call=False):
        regime = self.r.choice(["pre", "at_record", "post_near", "post_late", "periodic"])
        if regime == "pre":
            sw = self.r.choice([1, 2, 3, 5, 10, 20])
            n = self.r.choice([160, 190, 220]) if inlined_call else self.r.choice([120, 150, 180])
        elif regime == "at_record":
            sw = self.r.choice([55, 56, 57, 58, 59, 60, 113, 116] if inlined_call else [55, 56, 57, 58, 59, 60])
            n = self.r.choice([180, 210, 240]) if inlined_call else self.r.choice([130, 160, 190])
        elif regime == "post_near":
            sw = self.r.choice([72, 95, 128, 145] if inlined_call else [65, 72, 81, 95])
            n = self.r.choice([200, 230, 260]) if inlined_call else self.r.choice([140, 170, 200])
        elif regime == "post_late":
            sw = self.r.choice([140, 165, 190, 210] if inlined_call else [115, 140, 165])
            n = self.r.choice([240, 260, 280]) if inlined_call else self.r.choice([180, 210, 230])
        else:
            sw = self.r.choice([65, 125, 145] if inlined_call else [60, 75, 90])
            n = self.r.choice([210, 250]) if inlined_call else self.r.choice([160, 200])
        return regime, sw, n

    def emit_obs_helper(self):
        with self.block("local function obs_tbl(t)"):
            self.add('if type(t) ~= "table" then return type(t), (type(t) == "string" and #t or 0), 0, 0 end')
            self.add("local ok_l, len = pcall(function() return #t end)")
            self.add("local ic, pc, pi = 0, 0, 0")
            with self.block("local ok_i = pcall(function()", "end)"):
                with self.block("for idx, v in ipairs(t) do"):
                    self.add('local n = type(v) == "number" and math.floor(v * 8) or (type(v) == "string" and #v or (v == true and 1 or 0))')
                    self.add("ic = (ic + idx * (n + 1)) % 1000003")
            with self.block("local ok_p = pcall(function()", "end)"):
                with self.block("for k, v in pairs(t) do"):
                    self.add("pi = pi + 1")
                    self.add('local kn = type(k) == "number" and math.floor(k) or (type(k) == "string" and #k or 7)')
                    self.add('local vn = type(v) == "number" and math.floor(v * 8) or (type(v) == "string" and #v or (v == true and 1 or 0))')
                    self.add("pc = (pc * 31 + pi * 17 + kn * 7 + vn) % 1000003")
            self.add("return ok_l and len or -1, ok_i and ic or -1, ok_p and pc or -1, pi")

    def emit_selector(self, n, sw, regime, persist=False):
        """Pre-built 1/2 selector array so alias mutations can be branchless."""
        self.add("local sel = {}")
        self.add(f"for i = 1, {n} do sel[i] = 1 end")
        if persist:
            self.add(f"for i = {sw}, {n} do sel[i] = 2 end")
        elif regime == "periodic":
            step = self.r.choice([7, 11, 13])
            self.add(f"for i = {sw}, {n}, {step} do sel[i] = 2 end")
        else:
            self.add(f"sel[{sw}] = 2")
            if self.chance(.35) and sw + 1 <= n:
                self.add(f"sel[{sw + 1}] = 2")

    def emit_alias_setup(self, alias_kind, box_name, mut_body_fn, guard_two=None, suffix="", pre_mut_fn=None):
        """Emit helper for routing a mutation on `u` through `alias_kind`.

        When `guard_two` is True, the mutation runs only under `if idx == 2 then`,
        so warmup (`idx == 1`) compiles a non-precise optimized trace even when the
        mutation itself is precise-only or untraceable; when False, it runs on
        `box[1]` (`dummy`) during recording so the mutation op itself is traced.
        When `pre_mut_fn` is set, it runs unconditionally on `u` before the guard
        so the inlined handler/callee also executes a live inline store on every
        iteration.
        """
        if guard_two is None:
            guard_two = self.chance(.5)

        def emit_maybe_guarded(idx_var, u_var):
            if pre_mut_fn is not None:
                pre_mut_fn(u_var)
            if guard_two:
                with self.block(f"if {idx_var} == 2 then"):
                    mut_body_fn(u_var)
            else:
                mut_body_fn(u_var)

        if alias_kind == "upvalue":
            fn = f"uv_mut{suffix}"
            with self.block(f"local function {fn}(idx)"):
                self.add(f"local u = {box_name}[idx]")
                emit_maybe_guarded("idx", "u")
            return lambda idx_expr: self.add(f"{fn}({idx_expr})")
        if alias_kind == "handler":
            ev = self.r.choice(["__add", "__index", "__call", "__newindex"])
            tr = f"trig{suffix}"
            with self.block(f"local {tr} = setmetatable({{}}, {{", "})"):
                sig = f"{ev} = function(_, idx, _nv)" if ev == "__newindex" else f"{ev} = function(_, idx)"
                with self.block(sig, "end,"):
                    self.add(f"local u = {box_name}[idx]")
                    emit_maybe_guarded("idx", "u")
                    if ev != "__newindex":
                        self.add("return idx")
            if ev == "__add":
                return lambda idx_expr: self.add(f"local _ = {tr} + ({idx_expr})")
            if ev == "__index":
                return lambda idx_expr: self.add(f"local _ = {tr}[{idx_expr}]")
            if ev == "__newindex":
                return lambda idx_expr: self.add(f"{tr}[{idx_expr}] = 1")
            return lambda idx_expr: self.add(f"{tr}({idx_expr})")
        if alias_kind == "callee":
            fn = f"mut_callee{suffix}"
            with self.block(f"local function {fn}(u, idx)"):
                emit_maybe_guarded("idx", "u")
                self.add("return idx")
            return lambda idx_expr: self.add(f"{fn}({box_name}[{idx_expr}], {idx_expr})")
        if alias_kind == "local_alias":
            def invoke(idx_expr):
                self.add(f"local _idx{suffix} = {idx_expr}")
                self.add(f"local alias_u{suffix} = {box_name}[_idx{suffix}]")
                emit_maybe_guarded(f"_idx{suffix}", f"alias_u{suffix}")
            return invoke
        if alias_kind == "table_field":
            def invoke(idx_expr):
                self.add(f"local _idx{suffix} = {idx_expr}")
                self.add(f"local au{suffix} = {box_name}[_idx{suffix}]")
                emit_maybe_guarded(f"_idx{suffix}", f"au{suffix}")
            return invoke
        def invoke(idx_expr):
            self.add(f"local _idx{suffix} = {idx_expr}")
            self.add(f"local u{suffix} = {box_name}[_idx{suffix}]")
            emit_maybe_guarded(f"_idx{suffix}", f"u{suffix}")
        return invoke

    def emit_side_branch(self, var_i, acc_var, enabled):
        if not enabled:
            return
        d = self.r.choice([3, 5, 7])
        self.add(f"if {var_i} % {d} == 0 then {acc_var} = ({acc_var} + 3) % 1000003 else {acc_var} = ({acc_var} + 1) % 1000003 end")

    def build(self):
        prop = self.r.choice(self.PROPS)
        alias_kind = self.r.choice(self.ALIASES)
        ctrl = self.r.choice(["flat", "nested", "inlined", "side_branch"])
        regime, sw, n = self.pick_switch(inlined_call=(alias_kind in ("upvalue", "handler", "callee") or ctrl == "inlined"))

        self.emit_obs_helper()

        if prop == "value_type":
            self._build_value_type(alias_kind, ctrl, regime, sw, n)
        elif prop == "table_lane":
            self._build_table_lane(alias_kind, ctrl, regime, sw, n)
        elif prop == "grid_state":
            self._build_grid_state(alias_kind, ctrl, regime, sw, n)
        elif prop == "frozen":
            self._build_frozen(alias_kind, ctrl, regime, sw, n)
        elif prop == "metatable":
            self._build_metatable(alias_kind, ctrl, regime, sw, n)
        elif prop == "hash_key":
            self._build_hash_key(alias_kind, ctrl, regime, sw, n)
        elif prop == "table_len":
            self._build_table_len(alias_kind, ctrl, regime, sw, n)
        elif prop == "closure_id":
            self._build_closure_id(alias_kind, ctrl, regime, sw, n)
        elif prop == "coroutine":
            self._build_coroutine(alias_kind, ctrl, regime, sw, n)
        elif prop == "string_table":
            self._build_string_table(alias_kind, ctrl, regime, sw, n)
        elif prop == "pcall_error":
            self._build_pcall_error(alias_kind, ctrl, regime, sw, n)
        elif prop == "dual_mutate":
            self._build_dual_mutate(alias_kind, ctrl, regime, sw, n)
        elif prop == "inlined_nest":
            self._build_inlined_nest(alias_kind, ctrl, regime, sw, n)
        else:
            self._build_compound(alias_kind, ctrl, regime, sw, n)

    def _build_value_type(self, alias_kind, ctrl, regime, sw, n):
        if self.chance(.35):
            op_kind = self.r.choice(["sfmt_type_drift", "tonum_drift", "bitwise_drift", "tostr_mt_drift", "for_limit_drift"])
            self.emit_selector(n, sw, regime, persist=False)
            if op_kind == "for_limit_drift":
                lim_new = self.r.choice(["64.5", "65.0", "12.5", "0.0"])
                step_new = self.r.choice(["1.0", "2.0", "0.5"])
                self.add("local cfg = { lim = 64.0, step = 1.0 }")
                self.add("local dummy = { lim = 64.0, step = 1.0 }")
                self.add("local box = { dummy, cfg }")
                invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.lim = {lim_new}; {u}.step = {step_new}"))
                self.add("local acc = 0")
                with self.block(f"for outer = 1, {min(n, 90)} do"):
                    self.add("local lim, stp = cfg.lim, cfg.step")
                    with self.block("for j = 1.0, lim, stp do"):
                        if ctrl == "side_branch":
                            self.add("if math.floor(j) % 2 == 0 then acc = (acc + math.floor(j * 2)) % 1000003 else acc = (acc + math.floor(j) + 1) % 1000003 end")
                        else:
                            self.add("acc = (acc + math.floor(j * 2)) % 1000003")
                    invoke(f"sel[outer]")
                self.add("print(acc, cfg.lim, cfg.step, tostring({}))")
                return
            if op_kind == "tostr_mt_drift":
                self.add("local t = { 1, 2 }")
                self.add("local dummy = { 1, 2 }")
                self.add("local box = { dummy, t }")
                self.add('local tmt = { __tostring = function(x) return "TS_" .. #x end }')
                invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"setmetatable({u}, tmt)"))
                self.add("local acc = 0")
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("local s1 = tostring(t)")
                    invoke("sel[i]")
                    self.add("local s2 = tostring(t)")
                    self.add("acc = (acc + #s1 + #s2) % 1000003")
                self.add("print(acc, tostring(t), tostring({}))")
                return
            if op_kind == "sfmt_type_drift":
                new_v = self.r.choice(["3.5", '"abc"', "false", "nil", "{ 1 }"])
                self.add("local box = { { v = 7 }, { v = 7 } }")
                invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.v = {new_v}"))
                self.add('local function call_fmt(x, i) return string.format("%s:%d", x, i) end')
                self.add("local acc, err_cnt = 0, 0")
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("local ok, s = pcall(call_fmt, box[2].v, i)")
                    self.add("if ok then acc = (acc + #s + (string.codepoint(s, 1) or 0)) % 1000003 else err_cnt = err_cnt + 1 end")
                    invoke("sel[i]")
                self.add("print(acc, err_cnt, type(box[2].v), tostring({}))")
                return
            if op_kind == "tonum_drift":
                vals = self.r.choice([('"42"', '"3.5"'), ('"42"', '"bad"'), ('"42"', '42.25'), ('7', '-0.0')])
                self.add(f"local box = {{ {{ v = {vals[0]} }}, {{ v = {vals[0]} }} }}")
                invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.v = {vals[1]}"))
                self.add("local acc = 0")
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("local v = box[2].v")
                    self.add("local nv = tonumber(v)")
                    self.add('local mt = math.type(nv) == "integer" and 1 or (math.type(nv) == "float" and 2 or 3)')
                    self.add("acc = (acc + mt * 17 + (nv and math.floor(nv * 4) or 0)) % 1000003")
                    invoke("sel[i]")
                self.add("print(acc, tostring(tonumber(box[2].v)), math.type(tonumber(box[2].v)), tostring({}))")
                return
            self.add("local box = { { v = 13 }, { v = 13 } }")
            new_bv = self.r.choice(["2.5", "1125899906842624", '"9"', "true"])
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.v = {new_bv}"))
            self.add("local function do_bit(x, i) return ((x & 255) | (i << 1)) ~ (x // 2) end")
            self.add("local acc, err_cnt = 0, 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local ok, r = pcall(do_bit, box[2].v, i)")
                self.add("if ok then acc = (acc + math.floor(r)) % 1000003 else err_cnt = err_cnt + 1 end")
                invoke("sel[i]")
            self.add("print(acc, err_cnt, type(box[2].v), tostring({}))")
            return
        start_ty = self.r.choice(["int", "float", "bool"])
        new_ty = self.r.choice(["float", "string", "bool", "nil", "bigint", "int"])
        if new_ty == start_ty:
            new_ty = "float" if start_ty == "int" else "string"
        init_val = {"int": "7", "float": "1.25", "bool": "true"}[start_ty]
        mut_val = {
            "float": "3.5",
            "string": '"drift"',
            "bool": "false",
            "nil": "nil",
            "bigint": "1125899906842624",
            "int": "19",
        }[new_ty]
        self.add(f"local box = {{ dummy = {init_val}, v = {init_val} }}")
        self.add(f"local v = {init_val}")
        self.emit_selector(n, sw, regime, persist=self.chance(.5))
        if alias_kind == "upvalue":
            self.add(f"local function flip(idx) if idx == 2 then box.v = {mut_val} end end")
            trigger = lambda idx: self.add(f"flip({idx})")
        elif alias_kind == "handler":
            self.add(f"local tr = setmetatable({{}}, {{ __add = function(_, idx) if idx == 2 then box.v = {mut_val} end return idx end }})")
            trigger = lambda idx: self.add(f"local _ = tr + {idx}")
        elif alias_kind == "callee":
            self.add(f"local function set_box(b, idx) if idx == 2 then b.v = {mut_val} end end")
            trigger = lambda idx: self.add(f"set_box(box, {idx})")
        else:
            trigger = lambda idx: self.add(f"if {idx} == 2 then box.v = {mut_val} end")

        if ctrl == "inlined":
            with self.block("local function consume(x, i)"):
                self.add('if type(x) == "number" then return math.floor(x * 4) + i end')
                self.add('if type(x) == "string" then return #x * 17 + i end')
                self.add('if x == true then return 11 + i elseif x == false then return 23 + i end')
                self.add("return 31 + i")
        self.add("local acc, err_cnt = 0, 0")
        reps = 2 if ctrl == "nested" else 1
        with self.block(f"for outer = 1, {reps} do"):
            self.add(f"box.v = {init_val}; v = {init_val}")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                if ctrl == "inlined":
                    self.add("acc = (acc + consume(v, i)) % 1000003")
                else:
                    self.add('if type(v) == "number" then acc = (acc + math.floor(v * 4) + i) % 1000003')
                    self.add('elseif type(v) == "string" then acc = (acc + #v * 17 + i) % 1000003')
                    self.add("elseif v == true then acc = (acc + 11 + i) % 1000003")
                    self.add("else acc = (acc + 29 + i) % 1000003 end")
                trigger("sel[i]")
                self.add("v = box.v")
        self.add("local ok_a = pcall(function() return v + 1 end)")
        self.add("if not ok_a then err_cnt = err_cnt + 1 end")
        self.add("local t1, t2, t3, t4 = obs_tbl(v)")
        self.add("print(acc, type(v), err_cnt, t1, t2, t3, t4, tostring({}))")

    def _build_table_lane(self, alias_kind, ctrl, regime, sw, n):
        mode = self.r.choice([
            "persistent_widen", "fresh_row_hint", "fresh_row_hint",
            "append_mutate", "tclone_mut", "tmove_alias", "tsort_mut", "store_alias_load",
        ])
        if mode == "store_alias_load":
            sal_kind = self.r.choice(["alias_tbl_const_idx", "same_tbl_var_idx", "alias_rawset", "alias_tmove", "alias_tinsert"])
            self.add("local arr = { 10, 20, 30, 40, 50, 60 }")
            self.add("local dummy = { 10, 20, 30, 40, 50, 60 }")
            self.add("local box = { dummy, arr }")
            self.emit_selector(n, sw, regime, persist=False)
            self.add("local acc = 0")
            if sal_kind == "same_tbl_var_idx":
                self.add("local kbox = { 2, 1 }")
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("local k1 = 1")
                    self.add("local k2 = kbox[sel[i]]")
                    self.add("arr[k1] = i")
                    self.add("arr[k2] = 999")
                    self.add("acc = (acc + arr[k1] + arr[2]) % 1000003")
            elif sal_kind == "alias_tbl_const_idx":
                invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}[1] = 999"), guard_two=False)
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("local s_idx = sel[i]")
                    self.add("arr[1] = i")
                    invoke("s_idx")
                    self.add("acc = (acc + arr[1] + dummy[1]) % 1000003")
            elif sal_kind == "alias_rawset":
                invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"rawset({u}, 1, 999)"), guard_two=False)
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("arr[1] = i")
                    invoke("sel[i]")
                    self.add("acc = (acc + arr[1] + rawget(arr, 1)) % 1000003")
            elif sal_kind == "alias_tmove":
                self.add("local src_m = { 777, 888, 999 }")
                invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"table.move(src_m, 1, 2, 1, {u})"), guard_two=False)
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("arr[1] = i")
                    invoke("sel[i]")
                    self.add("acc = (acc + arr[1] + arr[2]) % 1000003")
            else:
                invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"table.insert({u}, 1, 999); table.remove({u})"), guard_two=False)
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("arr[1] = i")
                    invoke("sel[i]")
                    self.add("acc = (acc + arr[1] + arr[2]) % 1000003")
            self.add("local l1, i1, p1, c1 = obs_tbl(arr)")
            self.add("print(acc, arr[1], arr[2], l1, i1, p1, c1, tostring({}))")
            return
        if mode == "tclone_mut":
            self.add("local src = { 10, 20, 30, 40, x = 5 }")
            self.add("local dummy = { 10, 20, 30, 40, x = 5 }")
            self.add("local box = { dummy, src }")
            self.emit_selector(n, sw, regime, persist=False)
            mut_choice = self.r.choice(["freeze", "setmt", "widen", "hash_del", "hole"])
            self.add("local cmt = { __index = function() return 88 end }")
            def emit_cm(u):
                if mut_choice == "freeze":
                    self.add(f"if not table.isfrozen({u}) then table.freeze({u}) end")
                elif mut_choice == "setmt":
                    self.add(f"setmetatable({u}, cmt)")
                elif mut_choice == "widen":
                    self.add(f'{u}[2] = "wide"')
                elif mut_choice == "hash_del":
                    self.add(f"{u}.x = nil")
                else:
                    self.add(f"{u}[2] = nil")
            invoke = self.emit_alias_setup(alias_kind, "box", emit_cm)
            self.add("local acc, frz_cnt, last_c = 0, 0, nil")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local c = table.clone(src)")
                self.add("if table.isfrozen(c) then frz_cnt = frz_cnt + 1 else c[1] = i end")
                self.add("acc = (acc + #c + (c.x or 0) + (c.missing or 0)) % 1000003")
                self.add("last_c = c")
                invoke("sel[i]")
            self.add("local oid = tostring({})")
            self.add("local l1, i1, p1, c1 = obs_tbl(last_c)")
            self.add("print(acc, frz_cnt, getmetatable(last_c) ~= nil, oid, l1, i1, p1, c1, tostring({}))")
            return
        if mode == "tmove_alias":
            self.add("local a1 = { 1, 2, 3, 4, 5, 6 }")
            self.add("local a2 = { 10, 20, 30, 40, 50, 60 }")
            self.add("local box = { a2, a1 }")
            self.emit_selector(n, sw, regime, persist=False)
            mut_choice = self.r.choice(["overlap_self", "freeze_dst", "widen_src", "setmt_dst"])
            self.add("local mmt = { __newindex = function(t, k, v) rawset(t, k, v) end }")
            self.add("local st = { acc = 0, err_cnt = 0 }")
            with self.block("local function do_move(s, d)"):
                self.add("table.move(s, 1, 4, 2, d)")
                self.add("return #d + (type(d[2]) == 'number' and d[2] or 7)")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "st.acc", ctrl == "side_branch")
                if mut_choice == "overlap_self":
                    self.add("local dst = box[sel[i]]")
                    self.add("table.move(a1, 1, 4, 2, dst)")
                    self.add("a1[1] = (i % 97) + 1")
                    self.add("st.acc = (st.acc + (dst[2] or 0) + (dst[5] or 0)) % 1000003")
                else:
                    if mut_choice == "freeze_dst":
                        self.add("if sel[i] == 2 and not table.isfrozen(a2) then table.freeze(a2) end")
                    elif mut_choice == "widen_src":
                        self.add('if sel[i] == 2 then a1[2] = "str" end')
                    else:
                        self.add("if sel[i] == 2 then setmetatable(a2, mmt) end")
                    self.add("local ok, v = pcall(do_move, a1, a2)")
                    self.add("if ok then st.acc = (st.acc + v) % 1000003 else st.err_cnt = st.err_cnt + 1 end")
            self.add("local oid = tostring({})")
            self.add("local l1, i1, p1, c1 = obs_tbl(a1)")
            self.add("local l2, i2, p2, c2 = obs_tbl(a2)")
            self.add("print(st.acc, st.err_cnt, oid, l1, i1, p1, c1, l2, i2, tostring({}))")
            return
        if mode == "tsort_mut":
            self.add("local t = { 5, 2, 8, 1, 4 }")
            self.add("local dummy = { 5, 2, 8, 1, 4 }")
            self.add("local box = { dummy, t }")
            self.emit_selector(n, sw, regime, persist=False)
            mut_choice = self.r.choice(["put_str", "put_float", "freeze", "setmt"])
            self.add("local smt = { __index = function() return 1 end }")
            def emit_sm(u):
                if mut_choice == "put_str":
                    self.add(f'{u}[3] = "z"')
                elif mut_choice == "put_float":
                    self.add(f"{u}[3] = 2.5")
                elif mut_choice == "freeze":
                    self.add(f"if not table.isfrozen({u}) then table.freeze({u}) end")
                else:
                    self.add(f"setmetatable({u}, smt)")
            invoke = self.emit_alias_setup(alias_kind, "box", emit_sm)
            self.add("local function call_tsort(tbl) table.sort(tbl); return true end")
            self.add("local acc, err_cnt = 0, 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local ok = pcall(call_tsort, t)")
                self.add("if ok then acc = (acc + (type(t[1]) == 'number' and math.floor(t[1] * 4) or 9) + #t) % 1000003 else err_cnt = err_cnt + 1 end")
                self.add("if not table.isfrozen(t) and type(t[1]) == 'number' then t[1] = (i % 11) + 1 end")
                invoke("sel[i]")
            self.add("local oid = tostring({})")
            self.add("local l1, i1, p1, c1 = obs_tbl(t)")
            self.add("print(acc, err_cnt, oid, l1, i1, p1, c1, tostring({}))")
            return
        if mode == "append_mutate":
            mut_kind = self.r.choice(["hash_add", "widen_head", "setmt", "freeze", "hole_head"])
            init_el = self.r.choice(["i", "i * 0.5", "i % 2 == 0", "i % 200"])
            self.add("local arr, dummy = {}, {}")
            self.add("local box = { dummy, arr }")
            self.emit_selector(n, sw, regime, persist=False)
            self.add("local amt = { __newindex = function(t, k, v) rawset(t, k, v) end }")
            def emit_am(u):
                if mut_kind == "hash_add":
                    self.add(f"{u}.h = 7")
                elif mut_kind == "widen_head":
                    self.add(f'{u}[1] = "widen"')
                elif mut_kind == "setmt":
                    self.add(f"setmetatable({u}, amt)")
                elif mut_kind == "freeze":
                    self.add(f"if not table.isfrozen({u}) then table.freeze({u}) end")
                else:
                    self.add(f"{u}[1] = nil")
            invoke = self.emit_alias_setup(alias_kind, "box", emit_am)
            self.add("local st = { acc = 0, ok_cnt = 0, err_cnt = 0 }")
            with self.block("local function app_step(t, i)"):
                self.add(f"t[i] = {init_el}")
                self.add("return #t")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "st.acc", ctrl == "side_branch")
                if mut_kind == "freeze":
                    self.add("local ok, ln = pcall(app_step, arr, i)")
                    self.add("if ok then st.ok_cnt = st.ok_cnt + 1; st.acc = (st.acc + ln) % 1000003 else st.err_cnt = st.err_cnt + 1 end")
                else:
                    self.add(f"arr[i] = {init_el}")
                    self.add("st.ok_cnt = st.ok_cnt + 1")
                    self.add("st.acc = (st.acc + #arr) % 1000003")
                invoke("sel[i]")
            self.add("local oid = tostring({})")
            self.add("local l1, i1, p1, c1 = obs_tbl(arr)")
            self.add("print(st.acc, st.ok_cnt, st.err_cnt, oid, l1, i1, p1, c1, tostring(arr), tostring({}))")
            return
        if mode == "fresh_row_hint":
            widen_val = self.r.choice(['"wide"', "1.5", "true", "{ 9 }"])
            hint_sw = self.r.choice([55, 56, 57, 58, 59]) if self.chance(.6) else sw
            hint_n = max(n, hint_sw + 80)
            self.add("local ys = {}")
            self.add(f"for i = 1, {hint_n} do ys[i] = (i % 7) + 1 end")
            self.add(f"ys[1] = {widen_val}")
            win = self.r.choice([2, 3, 4])
            for off in range(win):
                if hint_sw + off <= hint_n:
                    self.add(f"ys[{hint_sw + off}] = {widen_val}")
            self.add("local rows = {}")
            self.add("local acc = 0")
            if ctrl == "inlined":
                self.add("local function mk_row(y) return { 1, y } end")
            with self.block(f"for i = 1, {hint_n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                if ctrl == "inlined":
                    self.add("rows[i] = mk_row(ys[i])")
                else:
                    self.add("rows[i] = { 1, ys[i] }")
                if self.chance(.4):
                    self.add("acc = (acc + rows[i][1]) % 1000003")
            start = min(hint_n - 10, max(hint_sw + win, 60))
            if start < 1:
                start = 1
            n = hint_n
            self.add("local m = {}")
            with self.block(f"for i = {start}, {n} do"):
                self.add(f"m[i - {start - 1}] = rows[i]")
            self.add("m[1][1] = 9")
            self.add("local r1 = m[1]")
            self.add("local oid = tostring({})")
            self.add("local l1, i1, p1, c1 = obs_tbl(r1)")
            self.add("local l2, i2, p2, c2 = obs_tbl(m)")
            self.add("print(acc, r1[1], tostring(r1[2]), oid, l1, i1, p1, c1, l2, i2, tostring({}))")
            return

        start_lane = self.r.choice(["int", "u8", "bool", "float", "empty"])
        widen_to = self.r.choice(["float", "string", "table", "bool", "bigint"])
        widen_expr = {
            "float": "2.5",
            "string": '"widen"',
            "table": "{ 3, 4 }",
            "bool": "true",
            "bigint": "1000000",
        }[widen_to]
        init_tbl = {
            "int": "{ 1000, 2000, 3000, 4000 }",
            "u8": "{ 1, 2, 3, 4 }",
            "bool": "{ true, false, true, false }",
            "float": "{ 1.5, 2.5, 3.5, 4.5 }",
            "empty": "{}",
        }[start_lane]
        self.add(f"local arr = {init_tbl}")
        if start_lane == "empty":
            self.add("for k = 1, 4 do arr[k] = k end")
        self.add("local dummy = { 1, 2, 3, 4 }")
        self.add("local box = { dummy, arr }")
        self.emit_selector(n, sw, regime, persist=False)
        wpos = self.r.choice([1, 2, 4])
        invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}[{wpos}] = {widen_expr}"))
        if ctrl == "inlined":
            with self.block("local function read_el(t, k)"):
                self.add("local v = t[k]")
                self.add('if type(v) == "number" then return math.floor(v * 4) end')
                self.add('if type(v) == "string" then return #v * 13 end')
                self.add('if type(v) == "table" then return #v * 7 end')
                self.add("return v == true and 5 or 2")
        self.add("local acc = 0")
        with self.block(f"for i = 1, {n} do"):
            self.emit_side_branch("i", "acc", ctrl == "side_branch")
            if ctrl == "nested":
                with self.block("for j = 1, 4 do"):
                    self.add("local v = arr[j]")
                    self.add('if type(v) == "number" then acc = (acc + math.floor(v * 4)) % 1000003')
                    self.add('elseif type(v) == "string" then acc = (acc + #v * 13) % 1000003')
                    self.add('elseif type(v) == "table" then acc = (acc + #v * 7) % 1000003')
                    self.add("else acc = (acc + (v == true and 5 or 2)) % 1000003 end")
            else:
                self.add("local idx = (i % 4) + 1")
                if ctrl == "inlined":
                    self.add("acc = (acc + read_el(arr, idx)) % 1000003")
                else:
                    self.add("local v = arr[idx]")
                    self.add('if type(v) == "number" then acc = (acc + math.floor(v * 4)) % 1000003')
                    self.add('elseif type(v) == "string" then acc = (acc + #v * 13) % 1000003')
                    self.add('elseif type(v) == "table" then acc = (acc + #v * 7) % 1000003')
                    self.add("else acc = (acc + (v == true and 5 or 2)) % 1000003 end")
            invoke("sel[i]")
            self.add(f"local va = arr[{wpos}]")
            self.add('if type(va) == "number" then acc = (acc + math.floor(va * 2)) % 1000003')
            self.add('elseif type(va) == "string" then acc = (acc + #va * 5) % 1000003')
            self.add('elseif type(va) == "table" then acc = (acc + #va * 3) % 1000003')
            self.add("else acc = (acc + (va == true and 9 or 1)) % 1000003 end")
        self.add("local l1, i1, p1, c1 = obs_tbl(arr)")
        self.add("print(acc, l1, i1, p1, c1, tostring(arr), tostring({}))")

    def _build_grid_state(self, alias_kind, ctrl, regime, sw, n):
        sub = self.r.choice(["absent_get", "row_view", "deflate_mid_loop", "plain_to_grid_op", "grid_sal"])
        if sub == "grid_sal":
            self.add("local g1 = { { 1, 2, 3, 4 }, { 5, 6, 7, 8 }, { 9, 10, 11, 12 }, { 13, 14, 15, 16 } }")
            self.add("local g2 = { { 1, 2, 3, 4 }, { 5, 6, 7, 8 }, { 9, 10, 11, 12 }, { 13, 14, 15, 16 } }")
            self.add("g1[1][1] = 1; g2[1][1] = 1")
            self.add("local box = { g2, g1 }")
            self.emit_selector(n, sw, regime, persist=False)
            self.add("local acc = 0")
            if self.chance(.5):
                invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}[2][2] = 999"), guard_two=False)
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("local s_idx = sel[i]")
                    self.add("g1[2][2] = i")
                    invoke("s_idx")
                    self.add("acc = (acc + g1[2][2] + g2[2][2]) % 1000003")
            else:
                self.add("local rbox = { 3, 2 }")
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("local r2 = rbox[sel[i]]")
                    self.add("g1[2][2] = i")
                    self.add("g1[r2][2] = 999")
                    self.add("acc = (acc + g1[2][2] + g1[3][2]) % 1000003")
            self.add("local oid = tostring({})")
            self.add("local l1, i1, p1, c1 = obs_tbl(g1)")
            self.add("print(acc, g1[2][2], oid, l1, i1, p1, c1, tostring({}))")
            return
        if sub == "plain_to_grid_op":
            op = self.r.choice([
                "rawget_row", "rawget_str", "rawset_row", "rawset_str", "rawlen",
                "tlen", "getmt", "setmt", "tfreeze", "tisfrozen", "tclone",
                "tinsert", "tremove", "tmove_src", "tmove_dst", "tnext", "sgsub_repl",
            ])
            self.add("local g = { { 1, 2, 3, 4 }, { 5, 6, 7, 8 }, { 9, 10, 11, 12 }, { 13, 14, 15, 16 } }")
            self.add("g[1][2] = 22")
            self.add("local plain = { { 1, 2, 3, 4 }, { 5, 6, 7, 8 }, { 9, 10, 11, 12 }, { 13, 14, 15, 16 } }")
            self.add("plain.tag = 1")
            self.add("local xs = {}")
            self.add(f"for i = 1, {n} do xs[i] = plain end")
            self.add(f"xs[{sw}] = g")
            self.add("local dst_t = { 1, 2, 3, 4 }")
            self.add("local pmt = { __index = function() return 7 end }")
            self.add("local acc, last_v = 0, nil")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local t = xs[i]")
                if op == "rawget_row":
                    self.add("local r = rawget(t, 2)")
                    self.add("if type(r) == 'table' then acc = (acc + (r[1] or 0)) % 1000003; last_v = r end")
                elif op == "rawget_str":
                    self.add("if rawget(t, 'missing') == nil then acc = acc + 1 end")
                elif op == "rawset_row":
                    self.add("local nw = { i, 2, 3, 4 }; rawset(t, 1, nw); acc = (acc + #t) % 1000003")
                elif op == "rawset_str":
                    self.add("rawset(t, 'k', i); acc = (acc + (t.k or 0)) % 1000003")
                elif op == "rawlen":
                    self.add("acc = (acc + rawlen(t)) % 1000003")
                elif op == "tlen":
                    self.add("acc = (acc + #t) % 1000003")
                elif op == "getmt":
                    self.add("if getmetatable(t) == nil then acc = acc + 1 end")
                elif op == "setmt":
                    self.add("setmetatable(t, pmt); acc = (acc + 1) % 1000003")
                elif op == "tfreeze":
                    self.add(f"local c = (i == {sw} and t or {{ 1, 2 }})")
                    self.add("if not table.isfrozen(c) then table.freeze(c) end; acc = acc + 1")
                elif op == "tisfrozen":
                    self.add("if not table.isfrozen(t) then acc = acc + 1 end")
                elif op == "tclone":
                    self.add("local c = table.clone(t); acc = (acc + #c) % 1000003; last_v = c")
                elif op == "tinsert":
                    self.add("if #t < 8 then table.insert(t, { 1, 2, 3, 4 }) end; acc = (acc + #t) % 1000003")
                elif op == "tremove":
                    self.add("if #t > 2 then local rm = table.remove(t); last_v = rm end; acc = (acc + #t) % 1000003")
                elif op == "tmove_src":
                    self.add("table.move(t, 1, 2, 1, dst_t); acc = (acc + #dst_t) % 1000003")
                elif op == "tmove_dst":
                    self.add("table.move(dst_t, 1, 2, 1, t); acc = (acc + #t) % 1000003")
                elif op == "tnext":
                    self.add("local k, v = next(t, nil); acc = (acc + (type(k) == 'number' and k or 7)) % 1000003; last_v = v")
                else:
                    self.add('local s, cnt = string.gsub("a-b", "%a", t); acc = (acc + #s + cnt) % 1000003')
            self.add("local oid = tostring({})")
            self.add("if type(last_v) == 'table' and type(last_v[2]) == 'number' then last_v[2] = 77 end")
            self.add("local l1, i1, p1, c1 = obs_tbl(g)")
            self.add("print(acc, oid, l1, i1, p1, c1, tostring({}))")
            return
        rows_n = self.r.choice([4, 6])
        cols_n = self.r.choice([4, 6])
        self.add("local g = {}")
        self.add(f"for r = 1, {rows_n} do g[r] = {{ 1, 2, 3, 4, 5, 6 }} end")
        self.add(f"for r = 1, {rows_n} do for c = 1, {cols_n} do g[r][c] = r * c end end")

        if sub == "absent_get":
            self.add("local plain = { a = 1 }")
            self.add("local xs = {}")
            self.add(f"for i = 1, {n} do xs[i] = plain end")
            self.add(f"xs[{sw}] = g")
            self.add("local acc, miss = 0, 0")
            if ctrl == "inlined":
                self.add("local function check_miss(t) return t.missing == nil and 1 or 0 end")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                if ctrl == "inlined":
                    self.add("miss = miss + check_miss(xs[i])")
                else:
                    self.add("if xs[i].missing == nil then miss = miss + 1 end")
            self.add("local oid = tostring({})")
            self.add("local l1, i1, p1, c1 = obs_tbl(g)")
            self.add("print(acc, miss, oid, l1, i1, p1, c1, tostring(g), tostring({}))")
            return

        if sub == "row_view":
            # Bank of inflated grids so grids remain inflated during recording and
            # late iterations (a single grid deflates on its very first bare row read).
            row_k = self.r.choice([1, 2, 3])
            self.add("local gs, rows_out, sink = {}, {}, {}")
            with self.block(f"for k = 1, {n} do"):
                self.add("local m = { { 1, 2, 3, 4 }, { 5, 6, 7, 8 }, { 9, 10, 11, 12 }, { 13, 14, 15, 16 } }")
                self.add("m[1][1] = k")
                self.add("gs[k] = m")
            if self.chance(.4):
                self.add("local plain2d = { { 1, 2, 3, 4 }, { 5, 6, 7, 8 }, { 9, 10, 11, 12 }, { 13, 14, 15, 16 } }")
                self.add("plain2d.tag = 1")
                self.add(f"for k = {sw}, {n} do gs[k] = plain2d end")
            self.add("local acc, eq_cnt, rlen_sum, last = 0, 0, 0, nil")
            if ctrl == "inlined":
                self.add(f"local function read_row(gt) return gt[{row_k}] end")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local gt = gs[i]")
                if self.chance(.5):
                    self.add("local scratch = { i }; sink[1] = scratch")
                if ctrl == "inlined":
                    self.add("local row = read_row(gt)")
                else:
                    self.add(f"local row = gt[{row_k}]")
                self.add("rows_out[i] = row")
                self.add("last = row")
            with self.block(f"for i = 1, {n} do"):
                self.add("local gt = gs[i]")
                self.add("local row = rows_out[i]")
                self.add(f"if gt[{row_k}] == row then eq_cnt = eq_cnt + 1 end")
                self.add("rlen_sum = rlen_sum + #row")
                self.add("row[2] = row[2] + 3")
                self.add("acc = (acc + row[1] + row[2]) % 1000003")
            self.add("local oid = tostring({})")
            self.add(f"local tail_ref = gs[{n}][{row_k}]")
            self.add("last[2] = 77")
            self.add(f"local g1_ref = gs[1][{row_k}]")
            self.add("local r1 = rows_out[1]")
            self.add("r1[3] = 88")
            self.add(f"local l1, i1, p1, c1 = obs_tbl(gs[{n}])")
            self.add(f"print(acc, eq_cnt, rlen_sum, tail_ref[2], last[2], tail_ref == last, g1_ref[3], r1[3], oid, l1, i1, p1, c1, tostring({{}}))")
            return

        deflate_op = self.r.choice(["hash_write", "row_string", "row_widen", "setmt", "freeze"])
        self.add("local dummy = {}")
        self.add(f"for r = 1, {rows_n} do dummy[r] = {{ 1, 2, 3, 4, 5, 6 }} end")
        self.add("local box = { dummy, g }")
        self.emit_selector(n, sw, regime, persist=False)
        self.add("local gmt = { __index = function() return 42 end }")
        def emit_def(u):
            if deflate_op == "hash_write":
                self.add(f"{u}.tag = 9")
            elif deflate_op == "row_string":
                self.add(f'{u}[1] = "flat"')
            elif deflate_op == "row_widen":
                self.add(f'{u}[1] = {{ 1.5, "w", 3, 4 }}')
            elif deflate_op == "setmt":
                self.add(f"setmetatable({u}, gmt)")
            else:
                self.add(f"if not table.isfrozen({u}) then table.freeze({u}) end")
        invoke = self.emit_alias_setup(alias_kind, "box", emit_def)
        with self.block("local function step_grid(gt, r, c)"):
            self.add("local row = gt[r]")
            self.add('if type(row) == "table" then')
            self.add("  local cur = row[c]")
            self.add('  if type(cur) == "number" then row[c] = cur + 1; return math.floor(cur) end')
            self.add("  return 7")
            self.add("end")
            self.add("return #row")
        self.add("local acc, err_cnt = 0, 0")
        with self.block(f"for i = 1, {n} do"):
            self.emit_side_branch("i", "acc", ctrl == "side_branch")
            self.add(f"local r = (i % {rows_n}) + 1")
            self.add(f"local c = (i % {cols_n}) + 1")
            self.add("local ok, v = pcall(step_grid, g, r, c)")
            self.add("if ok then acc = (acc + v) % 1000003 else err_cnt = err_cnt + 1 end")
            invoke("sel[i]")
        self.add("local oid = tostring({})")
        self.add("local l1, i1, p1, c1 = obs_tbl(g)")
        self.add("print(acc, err_cnt, oid, l1, i1, p1, c1, tostring(g), tostring({}))")

    def _build_frozen(self, alias_kind, ctrl, regime, sw, n):
        lifetime = self.r.choice(["per_iter_fresh", "per_iter_fresh", "persistent"])
        fresh_src = self.r.choice(["tnew", "tclone", "sencode"])
        write_op = self.r.choice(["astore", "hstore", "tinsert", "tremove", "tsort"])

        self.emit_selector(n, sw, regime, persist=False)
        self.add("local src = { 5, 2, 4, 1 }")
        self.add("local box = { {}, nil }")
        if lifetime == "persistent":
            self.add("local pt = { 5, 2, 4, 1, x = 0 }")
            self.add("box[2] = pt")

        invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"if not table.isfrozen({u}) then table.freeze({u}) end"), guard_two=(False if lifetime == "per_iter_fresh" else None))

        def emit_write(tvar):
            if write_op == "astore":
                self.add(f"{tvar}[1] = 99")
            elif write_op == "hstore":
                self.add(f"{tvar}.x = i")
            elif write_op == "tinsert":
                self.add(f"table.insert({tvar}, i)")
            elif write_op == "tremove":
                self.add(f"if #{tvar} > 1 then table.remove({tvar}) else {tvar}[1] = 99 end")
            else:
                self.add(f"table.sort({tvar})")

        self.add("local st = { acc = 0, ok_cnt = 0, last_t = nil }")

        if lifetime == "per_iter_fresh":
            with self.block("local function run_fresh()"):
                self.add("local acc = 0")
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("box[1] = {}")
                    if fresh_src == "tnew":
                        self.add("local t = { 5, 2, 4, 1 }")
                    elif fresh_src == "tclone":
                        self.add("local t = table.clone(src)")
                    else:
                        self.add('local t = string.encode("dcba")')
                    self.add("box[2] = t")
                    invoke("sel[i]")
                    emit_write("t")
                    self.add("acc = (acc + (t[1] or 0) + #t) % 1000003")
                    self.add("st.ok_cnt = i")
                    self.add("st.last_t = t")
                self.add("st.acc = acc")
            self.add("local ok, err = pcall(run_fresh)")
            self.add("local oid = tostring({})")
            self.add("local l1, i1, p1, c1 = obs_tbl(st.last_t)")
            self.add("print(ok, err ~= nil, st.acc, st.ok_cnt, oid, l1, i1, p1, c1, tostring({}))")
        else:
            with self.block("local function run_pers()"):
                self.add("local acc = 0")
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("box[1] = {}")
                    invoke("sel[i]")
                    emit_write("pt")
                    self.add("acc = (acc + (pt[1] or 0) + #pt) % 1000003")
                    self.add("st.ok_cnt = i")
                self.add("st.acc = acc")
            self.add("local ok, err = pcall(run_pers)")
            self.add("local oid = tostring({})")
            self.add("local l1, i1, p1, c1 = obs_tbl(pt)")
            self.add("print(ok, err ~= nil, st.acc, st.ok_cnt, oid, l1, i1, p1, c1, tostring(pt), tostring({}))")

    def _build_metatable(self, alias_kind, ctrl, regime, sw, n):
        lifetime = self.r.choice(["per_iter_fresh", "persistent"])
        mt_mode = self.r.choice(["add", "remove", "alter", "swap", "protect_mt"])
        if lifetime == "per_iter_fresh":
            mt_mode = "add"
        if mt_mode == "protect_mt":
            self.add("local mt = { a = 1 }")
            self.add("local dummy_mt = { a = 1 }")
            self.add("local t = setmetatable({ 1, 2 }, mt)")
            self.add("local box = { dummy_mt, mt }")
            self.emit_selector(n, sw, regime, persist=False)
            prot_op = self.r.choice(["add_lock", "remove_mt_from_t", "swap_mt_to_locked"])
            self.add('local locked_mt = { __metatable = "LOCKED" }')
            if prot_op == "add_lock":
                invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f'{u}.__metatable = "LOCKED"'))
            elif prot_op == "remove_mt_from_t":
                self.add("local tbox = { setmetatable({}, dummy_mt), t }")
                invoke = self.emit_alias_setup(alias_kind, "tbox", lambda u: self.add(f"setmetatable({u}, nil)"))
            else:
                self.add("local tbox = { setmetatable({}, dummy_mt), t }")
                invoke = self.emit_alias_setup(alias_kind, "tbox", lambda u: self.add(f"if type(getmetatable({u})) ~= 'string' then setmetatable({u}, locked_mt) end"))
            self.add("local acc = 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local g1 = getmetatable(t)")
                self.add('acc = (acc + (type(g1) == "table" and 3 or (type(g1) == "string" and #g1 * 11 or 1))) % 1000003')
                invoke("sel[i]")
                self.add("local g2 = getmetatable(t)")
                self.add('acc = (acc + (type(g2) == "table" and 5 or (type(g2) == "string" and #g2 * 13 or 2))) % 1000003')
            self.add("local oid = tostring({})")
            self.add("print(acc, tostring(getmetatable(t)), oid, tostring({}))")
            return
        fresh_src = self.r.choice(["tnew", "tclone", "sencode"])

        self.emit_selector(n, sw, regime, persist=False)
        self.add("local hst = { hits = 0 }")
        self.add("local acc, err_cnt = 0, 0")
        with self.block("local mt1 = {", "}"):
            self.add("__index = function(t, k) hst.hits = hst.hits + 1; return 11 end,")
            self.add("__newindex = function(t, k, v) hst.hits = hst.hits + 3 end,")
            self.add("__add = function(t, x) hst.hits = hst.hits + 5; return x + 10 end,")
            self.add("__len = function(t) hst.hits = hst.hits + 7; return 99 end,")
        with self.block("local mt2 = {", "}"):
            self.add("__index = function(t, k) hst.hits = hst.hits + 100; return 29 end,")
            self.add("__newindex = function(t, k, v) hst.hits = hst.hits + 200 end,")
            self.add("__add = function(t, x) hst.hits = hst.hits + 300; return x + 40 end,")
            self.add("__len = function(t) hst.hits = hst.hits + 400; return 44 end,")
        self.add("local src = { 1, 2 }")
        self.add("local box = { {}, nil }")
        if lifetime == "persistent":
            if mt_mode == "add":
                self.add("local pt = { 1, 2 }")
            else:
                self.add("local pt = setmetatable({ 1, 2 }, mt1)")
            self.add("box[2] = pt")

        def emit_mt_mut(u):
            if mt_mode == "add":
                self.add(f"setmetatable({u}, mt1)")
            elif mt_mode == "remove":
                self.add(f"setmetatable({u}, nil)")
            elif mt_mode == "swap":
                self.add(f"setmetatable({u}, mt2)")
            else:
                self.add(f"local m = getmetatable({u})")
                with self.block("if m then"):
                    self.add("m.__index = mt2.__index")
                    self.add("m.__newindex = mt2.__newindex")
                    self.add("m.__len = mt2.__len")

        invoke = self.emit_alias_setup(alias_kind, "box", emit_mt_mut, guard_two=(False if lifetime == "per_iter_fresh" else None))
        op_use = self.r.choice(["newindex", "index", "len", "add", "call", "eq_lt", "concat", "mix"])
        self.add("local function try_add(x, i) return x + i end")
        self.add("local function try_call(x, i) return x(i) end")
        self.add('local function try_concat(x) return x .. "!" end')
        self.add("local function try_lt(a, b) return a < b end")
        self.add("local peer = setmetatable({ 1, 2 }, mt1)")
        self.add("mt1.__call = function(t, x) hst.hits = hst.hits + 50; return x + 7 end")
        self.add("mt2.__call = function(t, x) hst.hits = hst.hits + 500; return x + 70 end")
        self.add('mt1.__concat = function(a, b) hst.hits = hst.hits + 11; return "m1" .. tostring(b) end')
        self.add('mt2.__concat = function(a, b) hst.hits = hst.hits + 110; return "m2" .. tostring(b) end')
        self.add("mt1.__eq = function(a, b) hst.hits = hst.hits + 13; return true end")
        self.add("mt2.__eq = function(a, b) hst.hits = hst.hits + 130; return false end")
        self.add("mt1.__lt = function(a, b) hst.hits = hst.hits + 17; return true end")
        self.add("mt2.__lt = function(a, b) hst.hits = hst.hits + 170; return false end")
        if mt_mode == "mutate_field" and self.chance(.4):
            self.add("local fb = { missing = 19 }")
            self.add("mt1.__index = fb")
        self.add("local last_t = nil")

        with self.block(f"for i = 1, {n} do"):
            self.emit_side_branch("i", "acc", ctrl == "side_branch")
            self.add("box[1] = {}")
            if lifetime == "per_iter_fresh":
                if fresh_src == "tnew":
                    self.add("local t = { 1, 2 }")
                elif fresh_src == "tclone":
                    self.add("local t = table.clone(src)")
                else:
                    self.add('local t = string.encode("ab")')
                self.add("box[2] = t")
                tvar = "t"
            else:
                tvar = "pt"
                self.add("local pre_m = pt.missing")
                self.add("if pre_m then acc = (acc + pre_m) % 1000003 end")
                self.add("acc = (acc + #pt) % 1000003")
            invoke("sel[i]")
            inner_reps = 3 if (ctrl == "nested" and lifetime == "persistent") else 1
            if inner_reps > 1:
                with self.block(f"for j = 1, {inner_reps} do"):
                    if op_use in ("newindex", "mix"):
                        self.add(f"{tvar}.z = i + j")
                    if op_use in ("index", "mix"):
                        self.add(f"local v = {tvar}.missing")
                        self.add("if v then acc = (acc + v) % 1000003 end")
                    if op_use in ("len", "mix"):
                        self.add(f"acc = (acc + #{tvar}) % 1000003")
                    if op_use == "add":
                        self.add(f"local ok, r = pcall(try_add, {tvar}, i + j)")
                        self.add("if ok then acc = (acc + r) % 1000003 else err_cnt = err_cnt + 1 end")
                    if op_use == "call":
                        self.add(f"local ok, r = pcall(try_call, {tvar}, i + j)")
                        self.add("if ok then acc = (acc + r) % 1000003 else err_cnt = err_cnt + 1 end")
                    if op_use == "concat":
                        self.add(f"local ok, r = pcall(try_concat, {tvar})")
                        self.add("if ok then acc = (acc + #r) % 1000003 else err_cnt = err_cnt + 1 end")
                    if op_use == "eq_lt":
                        self.add(f"if {tvar} == peer then acc = (acc + 3) % 1000003 end")
                        self.add(f"local ok, r = pcall(try_lt, {tvar}, peer)")
                        self.add("if ok then acc = (acc + (r and 7 or 1)) % 1000003 else err_cnt = err_cnt + 1 end")
            else:
                if op_use in ("newindex", "mix"):
                    self.add(f"{tvar}.z = i")
                if op_use in ("index", "mix"):
                    self.add(f"local v = {tvar}.missing")
                    self.add("if v then acc = (acc + v) % 1000003 end")
                if op_use in ("len", "mix"):
                    self.add(f"acc = (acc + #{tvar}) % 1000003")
                if op_use == "add":
                    self.add(f"local ok, r = pcall(try_add, {tvar}, i)")
                    self.add("if ok then acc = (acc + r) % 1000003 else err_cnt = err_cnt + 1 end")
                if op_use == "call":
                    self.add(f"local ok, r = pcall(try_call, {tvar}, i)")
                    self.add("if ok then acc = (acc + r) % 1000003 else err_cnt = err_cnt + 1 end")
                if op_use == "concat":
                    self.add(f"local ok, r = pcall(try_concat, {tvar})")
                    self.add("if ok then acc = (acc + #r) % 1000003 else err_cnt = err_cnt + 1 end")
                if op_use == "eq_lt":
                    self.add(f"if {tvar} == peer then acc = (acc + 3) % 1000003 end")
                    self.add(f"local ok, r = pcall(try_lt, {tvar}, peer)")
                    self.add("if ok then acc = (acc + (r and 7 or 1)) % 1000003 else err_cnt = err_cnt + 1 end")
            self.add(f"last_t = {tvar}")

        self.add("local oid = tostring({})")
        self.add("local l1, i1, p1, c1 = obs_tbl(last_t)")
        self.add("print(acc, hst.hits, err_cnt, oid, l1, i1, p1, c1, tostring({}))")

    def _build_hash_key(self, alias_kind, ctrl, regime, sw, n):
        sub = self.r.choice(["varkey_store", "delete_readd", "rehash_burst", "chained_field", "next_mutate", "pairs_mutate", "hash_sal"])
        if sub == "hash_sal":
            h_kind = self.r.choice(["alias_tbl_same_key", "same_tbl_var_key", "alias_rawset"])
            self.add("local t = { x = 1, y = 2, z = 3 }")
            self.add("local dummy = { x = 1, y = 2, z = 3 }")
            self.add("local box = { dummy, t }")
            self.emit_selector(n, sw, regime, persist=False)
            self.add("local acc = 0")
            if h_kind == "same_tbl_var_key":
                self.add('local kbox = { "y", "x" }')
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("local k2 = kbox[sel[i]]")
                    self.add("t.x = i")
                    self.add("t[k2] = 999")
                    self.add("acc = (acc + t.x + t.y) % 1000003")
            elif h_kind == "alias_tbl_same_key":
                invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.x = 999"), guard_two=False)
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("local s_idx = sel[i]")
                    self.add("t.x = i")
                    invoke("s_idx")
                    self.add("acc = (acc + t.x + dummy.x) % 1000003")
            else:
                invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f'rawset({u}, "x", 999)'), guard_two=False)
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "acc", ctrl == "side_branch")
                    self.add("t.x = i")
                    invoke("sel[i]")
                    self.add('acc = (acc + t.x + rawget(t, "x")) % 1000003')
            self.add("local l1, i1, p1, c1 = obs_tbl(t)")
            self.add("print(acc, t.x, t.y, l1, i1, p1, c1, tostring({}))")
            return
        if sub == "pairs_mutate":
            self.add("local t = { a = 1, b = 2, c = 3, d = 4 }")
            self.add("local dummy = { a = 1, b = 2, c = 3, d = 4 }")
            self.add("local box = { dummy, t }")
            self.emit_selector(n, sw, regime, persist=False)
            pm_op = self.r.choice(["delete", "rehash", "setmt", "val_widen_str", "val_widen_tbl"])
            self.add("local pmt = { __pairs = function(tbl) local done = false; return function() if done then return nil end done = true; return 'pm', 99 end end }")
            def emit_pm(u):
                if pm_op == "delete":
                    self.add(f"{u}.b = nil")
                elif pm_op == "rehash":
                    self.add(f'for j = 1, 16 do {u}["pk" .. j] = j end')
                elif pm_op == "val_widen_str":
                    self.add(f'{u}.c = "wide_val"')
                elif pm_op == "val_widen_tbl":
                    self.add(f"{u}.c = {{ 7, 8 }}")
                else:
                    self.add(f"setmetatable({u}, pmt)")
            invoke = self.emit_alias_setup(alias_kind, "box", emit_pm)
            self.add("local acc = 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                with self.block("for k, v in pairs(t) do"):
                    self.add("local vn = type(v) == 'number' and v or (type(v) == 'string' and #v or 11)")
                    self.add("acc = (acc + #k * 13 + vn) % 1000003")
                invoke("sel[i]")
            self.add("local oid = tostring({})")
            self.add("local l1, i1, p1, c1 = obs_tbl(t)")
            self.add("print(acc, oid, l1, i1, p1, c1, tostring(t), tostring({}))")
            return
        if sub == "chained_field":
            self.add("local inner1 = { c = 5, d = 11 }")
            self.add("local inner2 = { c = 99, d = 23 }")
            self.add("local outer = { b = inner1 }")
            self.add("local dummy = { b = inner1 }")
            self.add("local box = { dummy, outer }")
            self.emit_selector(n, sw, regime, persist=False)
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.b = inner2"))
            self.add("local acc = 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local pre = outer.b.c")
                invoke("sel[i]")
                self.add("local post = outer.b.c")
                self.add("outer.b.d = i")
                self.add("acc = (acc + pre + post + outer.b.d) % 1000003")
            self.add("local l1, i1, p1, c1 = obs_tbl(outer.b)")
            self.add("print(acc, inner1.d, inner2.d, l1, i1, p1, c1, tostring({}))")
            return
        if sub == "next_mutate":
            self.add("local t = { a = 1, b = 2, c = 3, d = 4 }")
            self.add("local dummy = { a = 1, b = 2, c = 3, d = 4 }")
            self.add("local box = { dummy, t }")
            self.emit_selector(n, sw, regime, persist=False)
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.b = nil; {u}.e = 55"))
            self.add("local function call_next(tbl, k) return next(tbl, k) end")
            self.add("local acc, err_cnt = 0, 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local k1, v1 = next(t, nil)")
                invoke("sel[i]")
                self.add("local ok, k2, v2 = pcall(call_next, t, k1)")
                self.add("if ok then acc = (acc + (v1 or 0) + (v2 or 0)) % 1000003 else err_cnt = err_cnt + 1 end")
            self.add("local l1, i1, p1, c1 = obs_tbl(t)")
            self.add("print(acc, err_cnt, l1, i1, p1, c1, tostring(t), tostring({}))")
            return
        self.add("local t = { x = 1, y = 2, z = 3, w = 4 }")
        self.add("local dummy = { x = 1, y = 2, z = 3, w = 4 }")
        self.add("local box = { dummy, t }")
        self.emit_selector(n, sw, regime, persist=False)

        if sub == "varkey_store":
            k_init = self.r.choice(['"y"', '"y"', '"x"'])
            self.add(f"local k = {k_init}")
            self.add('local kbox = { "x", "y" }')
            self.add("local acc = 0")
            if ctrl == "inlined":
                self.add("local function step_h(tbl, key, i) tbl.y = i; return (tbl[key] or 0) + (tbl.x or 0) end")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                if k_init != '"y"':
                    self.add(f"if i == {sw} then k = kbox[2] end")
                if ctrl == "inlined":
                    self.add("acc = (acc + step_h(t, k, i)) % 1000003")
                else:
                    self.add("t.y = i")
                    self.add("acc = (acc + (t[k] or 0) + (t.x or 0)) % 1000003")
                if self.chance(.4) and alias_kind != "direct":
                    self.add(f"if i == {sw} then box[2].x = i * 2 end")
            self.add("local l1, i1, p1, c1 = obs_tbl(t)")
            self.add("print(acc, t.y, t[k], l1, i1, p1, c1, tostring(t), tostring({}))")
            return

        if sub == "delete_readd":
            readd_at = min(n, sw + self.r.choice([5, 12, 20]))
            self.add("local sel_re = {}")
            self.add(f"for i = 1, {n} do sel_re[i] = 1 end")
            self.add(f"sel_re[{readd_at}] = 2")
            invoke_del = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.y = nil"))
            self.add('local k = "y"')
            self.add("local acc = 0")
            if ctrl == "inlined":
                self.add("local function read_hk(tbl, key) return (tbl.y or 13) + (tbl[key] or 29) end")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                if ctrl == "nested":
                    with self.block("for j = 1, 4 do"):
                        self.add("acc = (acc + (t.y or 13) + (t[k] or 29) + j) % 1000003")
                elif ctrl == "inlined":
                    self.add("acc = (acc + read_hk(t, k)) % 1000003")
                else:
                    self.add("local v = t.y")
                    self.add("local vk = t[k]")
                    self.add("acc = (acc + (v or 13) + (vk or 29)) % 1000003")
                invoke_del("sel[i]")
                self.add("acc = (acc + (t.y or 31) + (t[k] or 37)) % 1000003")
                self.add("if sel_re[i] == 2 then box[2].y = i * 3 end")
                self.add("acc = (acc + (t.y or 41)) % 1000003")
            self.add("local l1, i1, p1, c1 = obs_tbl(t)")
            self.add("print(acc, tostring(t.y), l1, i1, p1, c1, tostring(t), tostring({}))")
            return

        burst = self.r.choice([12, 24])
        def emit_rehash(u):
            self.add(f'for j = 1, {burst} do {u}["rk" .. j] = j * 3 end')
            self.add(f"{u}.y = 777")
        invoke = self.emit_alias_setup(alias_kind, "box", emit_rehash)
        self.add('local k = "y"')
        self.add("local acc = 0")
        with self.block(f"for i = 1, {n} do"):
            self.emit_side_branch("i", "acc", ctrl == "side_branch")
            self.add("acc = (acc + (t.y or 0) + (t[k] or 0) + (t.z or 0)) % 1000003")
            invoke("sel[i]")
            self.add("acc = (acc + (t.y or 0) + (t[k] or 0)) % 1000003")
            self.add("t.z = (t.z + 1) % 997")
        self.add("local l1, i1, p1, c1 = obs_tbl(t)")
        self.add("print(acc, t.y, t.z, l1, i1, p1, c1, tostring(t), tostring({}))")

    def _build_table_len(self, alias_kind, ctrl, regime, sw, n):
        init_len = self.r.choice([6, 10, 14])
        op = self.r.choice(["shrink_remove", "shrink_nil", "hole", "insert_front", "move_shift", "ipairs_mutate"])
        if op == "ipairs_mutate":
            sub_m = self.r.choice(["shrink", "hole", "widen_str", "setmt", "freeze"])
            self.add("local t, dummy = {}, {}")
            self.add(f"for k = 1, {init_len} do t[k] = k * 3; dummy[k] = k end")
            self.add("local box = { dummy, t }")
            self.emit_selector(n, sw, regime, persist=False)
            self.add("local imt = { __ipairs = function(tbl) local function it(a, i) i = i + 1; if i <= 2 then return i, 777 end end return it, tbl, 0 end }")
            def emit_im(u):
                if sub_m == "shrink":
                    self.add(f"if #{u} > 2 then table.remove({u}) end")
                elif sub_m == "hole":
                    self.add(f"{u}[3] = nil")
                elif sub_m == "widen_str":
                    self.add(f'{u}[2] = "str"')
                elif sub_m == "setmt":
                    self.add(f"setmetatable({u}, imt)")
                else:
                    self.add(f"if not table.isfrozen({u}) then table.freeze({u}) end")
            invoke = self.emit_alias_setup(alias_kind, "box", emit_im)
            self.add("local acc = 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                with self.block("for idx, v in ipairs(t) do"):
                    self.add('if type(v) == "number" then acc = (acc + idx * v) % 1000003 else acc = (acc + idx * #v) % 1000003 end')
                invoke("sel[i]")
            self.add("local oid = tostring({})")
            self.add("local l1, i1, p1, c1 = obs_tbl(t)")
            self.add("print(acc, #t, oid, l1, i1, p1, c1, tostring(t), tostring({}))")
            return
        self.add("local t, dummy = {}, {}")
        self.add(f"for k = 1, {init_len} do t[k] = k * 3; dummy[k] = k end")
        self.add("local box = { dummy, t }")
        self.emit_selector(n, sw, regime, persist=False)

        def emit_len_mut(u):
            if op == "shrink_remove":
                self.add(f"if #{u} > 2 then table.remove({u}) end")
            elif op == "shrink_nil":
                self.add(f"if #{u} > 2 then {u}[#{u}] = nil end")
            elif op == "hole":
                self.add(f"if #{u} >= 4 then {u}[2] = nil end")
            elif op == "insert_front":
                self.add(f"table.insert({u}, 1, 99)")
            else:
                self.add(f"if #{u} >= 4 then table.move({u}, 2, #{u}, 1); {u}[#{u}] = nil end")

        invoke = self.emit_alias_setup(alias_kind, "box", emit_len_mut)
        self.add("local acc = 0")
        if ctrl == "inlined":
            self.add("local function probe_len(tbl) local l = #tbl return l * 7 + (tbl[1] or 0) + (tbl[l] or 0) end")
        with self.block(f"for i = 1, {n} do"):
            self.emit_side_branch("i", "acc", ctrl == "side_branch")
            if ctrl == "nested":
                with self.block("for j = 1, 4 do"):
                    self.add("local len = #t")
                    self.add("acc = (acc + len * 7 + (t[j] or 0) + (t[len] or 0)) % 1000003")
            elif ctrl == "inlined":
                self.add("acc = (acc + probe_len(t)) % 1000003")
            else:
                self.add("local len = #t")
                self.add("acc = (acc + len * 7 + (t[1] or 0) + (t[len] or 0)) % 1000003")
            invoke("sel[i]")
            self.add("if #t >= 1 then t[1] = ((t[1] or 0) + 1) % 997 end")
        self.add("local l1, i1, p1, c1 = obs_tbl(t)")
        self.add("print(acc, #t, l1, i1, p1, c1, tostring(t), tostring({}))")

    def _build_closure_id(self, alias_kind, ctrl, regime, sw, n):
        sub = self.r.choice([
            "ro_swap", "slot_alias", "mutable_cell", "nested_chain",
            "return_rebind", "alias_field_swap", "builtin_swap", "upval_alias_write",
            "multret_drift",
        ])
        if sub == "multret_drift":
            new_ret = self.r.choice(["return i", "return", "return i, i + 1, i + 2"])
            self.add("local function f2(i) return i, i * 2 + 1 end")
            self.add(f"local function fn_alt(i) {new_ret} end")
            self.add("local function sum3(a, b, c) return (a or 0) + (b or 5) + (c or 11) end")
            self.add("local cb = { f = f2 }")
            self.add("local dummy = { f = f2 }")
            self.add("local box = { dummy, cb }")
            self.emit_selector(n, sw, regime, persist=False)
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.f = fn_alt"))
            self.add("local acc = 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local a, b, c = cb.f(i)")
                self.add("local s = sum3(1, cb.f(i))")
                self.add("local pk = { 9, cb.f(i) }")
                self.add("acc = (acc + (a or 3) + (b or 7) + (c or 13) + s + #pk + (pk[2] or 0)) % 1000003")
                invoke("sel[i]")
            self.add("print(acc, tostring({}))")
            return
        if sub == "builtin_swap":
            self.add("local function lua_fn(x) return math.floor(x) + 17 end")
            pair = self.r.choice([
                ("math.floor", "math.ceil"),
                ("math.abs", "lua_fn"),
                ("lua_fn", "math.floor"),
            ])
            self.add(f"local f, g = {pair[0]}, {pair[1]}")
            self.add("local cb = { f = f }")
            self.add("local dummy = { f = f }")
            self.add("local box = { dummy, cb }")
            self.emit_selector(n, sw, regime, persist=False)
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.f = g"))
            self.add("local acc = 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local x = i * 0.5 - 10.25")
                self.add("local fn = cb.f")
                self.add("acc = (acc + math.floor(fn(x) * 4)) % 1000003")
                invoke("sel[i]")
            self.add("print(acc, tostring({}))")
            return
        if sub == "upval_alias_write":
            with self.block("local function mk_pair(init)"):
                self.add("local v = init")
                self.add("return function() return v end, function(x) v = x end")
            self.add("local rd, wr = mk_pair(5)")
            self.add("local dummy_rd, dummy_wr = mk_pair(5)")
            self.add("local box = { { wr = dummy_wr }, { wr = wr } }")
            self.emit_selector(n, sw, regime, persist=False)
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.wr(77)"), guard_two=False)
            self.add("local acc = 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("wr(i)")
                invoke("sel[i]")
                self.add("local post = rd()")
                self.add("acc = (acc + post + dummy_rd()) % 1000003")
            self.add("print(acc, rd(), dummy_rd(), tostring({}))")
            return
        if sub == "alias_field_swap":
            self.add("local function mk_cb(k) local c = k return function(x) c = c + 1; return x + c end end")
            self.add("local f1, f2 = mk_cb(1), mk_cb(50)")
            self.add("local cb = { f = f1 }")
            self.add("local dummy = { f = f1 }")
            self.add("local box = { dummy, cb }")
            self.emit_selector(n, sw, regime, persist=False)
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.f = f2"))
            self.add("local acc = 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                if ctrl == "nested":
                    with self.block("for j = 1, 3 do"):
                        self.add("acc = (acc + cb.f(i + j)) % 1000003")
                else:
                    self.add("local fn = cb.f")
                    self.add("acc = (acc + fn(i)) % 1000003")
                invoke("sel[i]")
            self.add("print(acc, cb.f(0), f1(0), f2(0), tostring({}))")
            return
        if sub == "ro_swap":
            self.add("local function mk_add(k) return function(x) return x + k end end")
            self.add("local f, g, inv = mk_add(1), mk_add(100), mk_add(7)")
            self.add("local acc = 0")
            swap_always = self.chance(.6)
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("acc = (acc + f(i) + inv(1)) % 1000003")
                if swap_always:
                    self.add("f, g = g, f")
                else:
                    self.add(f"if i >= {sw} then f, g = g, f end")
            self.add("print(acc, f(0), g(0), tostring({}))")
            return

        if sub == "slot_alias":
            with self.block("local function run_sa(other)"):
                self.add("local a = 10")
                self.add("local function rd() return a end")
                self.add("if other == nil then return run_sa(rd) end")
                self.add("local f, g = rd, other")
                self.add("local s = 0")
                swap_always = self.chance(.6)
                with self.block(f"for i = 1, {n} do"):
                    self.emit_side_branch("i", "s", ctrl == "side_branch")
                    self.add("s = (s + f()) % 1000003")
                    self.add("a = i")
                    if swap_always:
                        self.add("f, g = g, f")
                    else:
                        self.add(f"if i >= {sw} then f, g = g, f end")
                self.add("return s")
            self.add("print(run_sa(nil), tostring({}))")
            return

        if sub == "mutable_cell":
            self.add("local function mk_ctr(c0) local c = c0 return function() c = c + 1; return c end end")
            self.add("local f, g = mk_ctr(0), mk_ctr(10)")
            self.add("local acc = 0")
            swap_always = self.chance(.6)
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("acc = (acc + f()) % 1000003")
                if swap_always:
                    self.add("f, g = g, f")
                else:
                    self.add(f"if i >= {sw} then f, g = g, f end")
            self.add("print(acc, f(), g(), tostring({}))")
            return

        if sub == "nested_chain":
            self.add("local function mk_nest(k) local function inn(x) return x + k end return function(x) return inn(x) end end")
            self.add("local f, g = mk_nest(3), mk_nest(50)")
            self.add("local acc = 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("acc = (acc + f(i)) % 1000003")
                self.add("f, g = g, f")
            self.add("print(acc, f(0), g(0), tostring({}))")
            return

        self.add("local function mk_step(k) local nxt; local function fn(x) return x + k, nxt end return fn, function(p) nxt = p end end")
        self.add("local fa, sa = mk_step(2)")
        self.add("local fb, sb = mk_step(37)")
        self.add("sa(fb); sb(fa)")
        self.add("local acc = 0")
        with self.block(f"for i = 1, {n} do"):
            self.emit_side_branch("i", "acc", ctrl == "side_branch")
            self.add("local v; v, fa = fa(i)")
            self.add("acc = (acc + v) % 1000003")
        self.add("print(acc, tostring({}))")

    def _build_coroutine(self, alias_kind, ctrl, regime, sw, n):
        sub = self.r.choice(["swap_co", "close_foreign_uv"])
        if sub == "swap_co":
            with self.block("local function mk_co(k)"):
                with self.block("return coroutine.create(function()", "end)"):
                    self.add("local s = k")
                    with self.block(f"for step = 1, {n + 10} do"):
                        self.add("s = (s + step + k) % 1000003")
                        self.add("coroutine.yield(s)")
            self.add("local c1, c2 = mk_co(3), mk_co(41)")
            self.add("local box = { c1, c2 }")
            self.emit_selector(n, sw, regime, persist=True)
            self.add("local acc, err_cnt = 0, 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local co = box[sel[i]]")
                self.add("local ok, v = coroutine.resume(co)")
                self.add("if ok and v then acc = (acc + v) % 1000003 else err_cnt = err_cnt + 1 end")
            self.add("print(acc, err_cnt, coroutine.status(c1), coroutine.status(c2), tostring({}))")
            return

        with self.block("local function mk_uv_co(init)"):
            self.add("local reader, writer")
            with self.block("local co = coroutine.create(function()", "end)"):
                self.add("local x = init")
                self.add("reader = function() return x end")
                self.add("writer = function(d) x = x + d; return x end")
                self.add("coroutine.yield(x)")
                self.add("x = x + 100")
                self.add("return x")
            self.add("coroutine.resume(co)")
            self.add("return co, reader, writer")
        self.add("local co, rd, wr = mk_uv_co(5)")
        self.add("local dummy_co = coroutine.create(function() coroutine.yield(1) end)")
        self.add("coroutine.resume(dummy_co)")
        self.add("local box = { dummy_co, co }")
        self.emit_selector(n, sw, regime, persist=False)
        invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"if coroutine.status({u}) == 'suspended' then coroutine.resume({u}) end"))
        self.add("local acc = 0")
        with self.block(f"for i = 1, {n} do"):
            self.emit_side_branch("i", "acc", ctrl == "side_branch")
            self.add("acc = (acc + rd() + wr(1)) % 1000003")
            invoke("sel[i]")
        self.add("print(acc, rd(), coroutine.status(co), tostring({}))")

    def _build_string_table(self, alias_kind, ctrl, regime, sw, n):
        w1 = self.r.choice(["hi", "abc", "hello"])
        w2 = self.r.choice(["abcdefgh", "mahina01", "xyz12345"])
        st_kind = self.r.choice(["carry", "carry", "carry", "carry", "sdecode_mut", "tconcat_mut", "sgsub_repl_mut", "gmatch_mut", "scodes_mut", "sjoin_mt_mut"])
        if st_kind == "gmatch_mut":
            self.add(f'local s = string.rep("ab12 cd34 ", {n})')
            self.add('local it, st = string.gmatch(s, "(%a+)(%d+)")')
            self.add('local it_d, st_d = string.gmatch(s, "(%a+)(%d+)")')
            self.add("local box = { st_d, st }")
            self.emit_selector(n, sw, regime, persist=False)
            gm_mut = self.r.choice(["reset_pos", "swap_subj", "swap_pat", "freeze_st", "setmt_st"])
            self.add('local s2 = string.rep("xy99 ", 200)')
            self.add("local gmt = { __index = function() return 1 end }")
            def emit_gm(u):
                if gm_mut == "reset_pos":
                    self.add(f"{u}[3] = 0")
                elif gm_mut == "swap_subj":
                    self.add(f"{u}[1] = s2")
                elif gm_mut == "swap_pat":
                    self.add(f'{u}[2] = "(%a+)"')
                elif gm_mut == "freeze_st":
                    self.add(f"if not table.isfrozen({u}) then table.freeze({u}) end")
                else:
                    self.add(f"setmetatable({u}, gmt)")
            invoke = self.emit_alias_setup(alias_kind, "box", emit_gm)
            self.add("local function step_gm(f, state) return f(state) end")
            self.add("local acc, err_cnt = 0, 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local ok, a, b = pcall(step_gm, it, st)")
                self.add("if ok and a then acc = (acc + #a + (string.codepoint(a, 1) or 0) + (b and #b or 0)) % 1000003 elseif not ok then err_cnt = err_cnt + 1 end")
                invoke("sel[i]")
            self.add("print(acc, err_cnt, st[3], table.isfrozen(st), tostring({}))")
            return
        if st_kind == "scodes_mut":
            self.add('local holder = { s = "abcdefghij" }')
            self.add('local dummy = { s = "abcdefghij" }')
            self.add("local box = { dummy, holder }")
            self.emit_selector(n, sw, regime, persist=False)
            new_s = self.r.choice(['"a\\u{00e9}\\u{4e2d}\\u{1f600}"', '""', '"0123456789abcdef"'])
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.s = {new_s}"))
            self.add("local acc = 0")
            with self.block(f"for i = 1, {min(n, 90)} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                with self.block("for pos, cp in string.codes(holder.s) do"):
                    self.add("acc = (acc + pos * 7 + cp) % 1000003")
                invoke("sel[i]")
            self.add("print(acc, #holder.s, tostring({}))")
            return
        if st_kind == "sjoin_mt_mut":
            self.add("local box = { { v = 7 }, { v = 7 } }")
            self.emit_selector(n, sw, regime, persist=False)
            self.add('local tmt = { __tostring = function() return "TMPL" end }')
            new_v = self.r.choice(['"hello"', "3.5", "false", "nil", "setmetatable({}, tmt)"])
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.v = {new_v}"))
            self.add("local acc = 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local x = box[2].v")
                self.add("local s = `${i}:${x}:end`")
                self.add("acc = (acc + #s + (string.codepoint(s, 1) or 0)) % 1000003")
                invoke("sel[i]")
            self.add("print(acc, type(box[2].v), tostring({}))")
            return
        if st_kind == "sgsub_repl_mut":
            self.add('local repl = { a = "AA", b = "BB", c = "CC" }')
            self.add('local dummy = { a = "AA", b = "BB", c = "CC" }')
            self.add("local box = { dummy, repl }")
            self.emit_selector(n, sw, regime, persist=False)
            mut_choice = self.r.choice(["val_num", "val_tbl", "val_false", "del_key", "setmt", "freeze", "swap_to_str"])
            self.add('local gmt = { __index = function(_, k) return "MT_" .. k end }')
            self.add("local holder = { r = repl }")
            def emit_gs(u):
                if mut_choice == "val_num":
                    self.add(f"{u}.a = 42")
                elif mut_choice == "val_tbl":
                    self.add(f"{u}.a = {{ 1 }}")
                elif mut_choice == "val_false":
                    self.add(f"{u}.a = false")
                elif mut_choice == "del_key":
                    self.add(f"{u}.a = nil")
                elif mut_choice == "setmt":
                    self.add(f"setmetatable({u}, gmt)")
                elif mut_choice == "freeze":
                    self.add(f"if not table.isfrozen({u}) then table.freeze({u}) end")
                else:
                    self.add(f'if {u} == repl then holder.r = "XX" end')
            if mut_choice == "swap_to_str":
                invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f'if {u} == repl then holder.r = "XX" end'))
            else:
                invoke = self.emit_alias_setup(alias_kind, "box", emit_gs)
            self.add('local function call_sgsub(r) return string.gsub("a-b-c-d", "%a", r) end')
            self.add("local acc, err_cnt = 0, 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local ok, s, cnt = pcall(call_sgsub, holder.r)")
                self.add("if ok then acc = (acc + #s + cnt * 7 + (string.codepoint(s, 1) or 0)) % 1000003 else err_cnt = err_cnt + 1 end")
                invoke("sel[i]")
            self.add("local l1, i1, p1, c1 = obs_tbl(repl)")
            self.add("print(acc, err_cnt, l1, i1, p1, c1, tostring({}))")
            return
        if st_kind == "sdecode_mut":
            self.add('local buf = string.encode("abcdef")')
            self.add('local dummy = string.encode("abcdef")')
            self.add("local box = { dummy, buf }")
            self.emit_selector(n, sw, regime, persist=False)
            mut_choice = self.r.choice(["change_byte", "widen_str", "shrink", "freeze"])
            def emit_sd(u):
                if mut_choice == "change_byte":
                    self.add(f"{u}[1] = 90")
                elif mut_choice == "widen_str":
                    self.add(f'{u}[2] = "bad"')
                elif mut_choice == "shrink":
                    self.add(f"if #{u} > 2 then table.remove({u}) end")
                else:
                    self.add(f"if not table.isfrozen({u}) then table.freeze({u}) end")
            invoke = self.emit_alias_setup(alias_kind, "box", emit_sd)
            self.add("local function call_sdec(b) return string.decode(b) end")
            self.add("local acc, err_cnt = 0, 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local ok, s = pcall(call_sdec, buf)")
                self.add("if ok then acc = (acc + #s + (string.codepoint(s, 1) or 0)) % 1000003 else err_cnt = err_cnt + 1 end")
                invoke("sel[i]")
            self.add("local l1, i1, p1, c1 = obs_tbl(buf)")
            self.add("print(acc, err_cnt, l1, i1, p1, c1, tostring({}))")
            return
        if st_kind == "tconcat_mut":
            self.add('local parts = { "aa", "bb", "cc", "dd" }')
            self.add('local dummy = { "aa", "bb", "cc", "dd" }')
            self.add("local box = { dummy, parts }")
            self.emit_selector(n, sw, regime, persist=False)
            mut_choice = self.r.choice(["put_num", "put_tbl", "setmt_tostr", "shrink"])
            self.add('local ts_mt = { __tostring = function() return "MT" end }')
            def emit_tc(u):
                if mut_choice == "put_num":
                    self.add(f"{u}[2] = 123")
                elif mut_choice == "put_tbl":
                    self.add(f"{u}[2] = {{ 1 }}")
                elif mut_choice == "setmt_tostr":
                    self.add(f"{u}[2] = setmetatable({{}}, ts_mt)")
                else:
                    self.add(f"if #{u} > 1 then table.remove({u}) end")
            invoke = self.emit_alias_setup(alias_kind, "box", emit_tc)
            if self.chance(.5):
                self.add('local function call_tcat(t) return table.concat(t, ",", 1, #t) end')
            else:
                self.add('local function call_tcat(t) return table.concat(t, ",") end')
            self.add("local acc, err_cnt = 0, 0")
            with self.block(f"for i = 1, {n} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                self.add("local ok, s = pcall(call_tcat, parts)")
                self.add("if ok then acc = (acc + #s + (string.codepoint(s, 1) or 0)) % 1000003 else err_cnt = err_cnt + 1 end")
                invoke("sel[i]")
            self.add("local l1, i1, p1, c1 = obs_tbl(parts)")
            self.add("print(acc, err_cnt, l1, i1, p1, c1, tostring({}))")
            return
        if ctrl == "nested" or self.chance(.65):
            inner = self.r.choice([2, 3, 4, 6])
            outer = self.r.choice([120, 160, 200])
            mode = self.r.choice(["encode_only", "encode_only", "encode_decode", "alias_swap"])
            with self.block("local function step_st(init_x)"):
                self.add("local cur, acc = init_x, 0")
                with self.block(f"for i = 1, {inner} do"):
                    self.add("acc = acc + #cur")
                    if mode == "encode_only":
                        self.add(f'cur = string.encode("{w2}")')
                    elif mode == "encode_decode":
                        self.add('if type(cur) == "string" then cur = string.encode(cur) else cur = string.decode(cur) end')
                    else:
                        self.add(f'local enc = string.encode("{w2}")')
                        self.add(f'local box = {{ "{w2}", enc }}')
                        self.add("cur = box[(i % 2) + 1]")
                self.add("return acc, cur")
            self.add("local tot, last_c = 0, nil")
            with self.block(f"for k = 1, {outer} do"):
                self.add(f'local a, c = step_st("{w1}")')
                self.add("tot = tot + a; last_c = c")
            self.add("local l1, i1, p1, c1 = obs_tbl(last_c)")
            self.add("print(tot, type(last_c), l1, i1, p1, c1, tostring({}))")
            return

        self.emit_selector(n, sw, regime, persist=True)
        self.add(f'local box = {{ "{w1}", string.encode("{w2}") }}')
        self.add(f'local cur = "{w1}"')
        self.add("local acc = 0")
        with self.block(f"for i = 1, {n} do"):
            self.emit_side_branch("i", "acc", ctrl == "side_branch")
            self.add("acc = (acc + #cur) % 1000003")
            self.add('if type(cur) == "string" then acc = (acc + #string.sub(cur, 1, 2)) % 1000003 else acc = (acc + (cur[1] or 0)) % 1000003 end')
            self.add("cur = box[sel[i]]")
        self.add("local l1, i1, p1, c1 = obs_tbl(cur)")
        self.add("print(acc, type(cur), l1, i1, p1, c1, tostring({}))")

    def _build_pcall_error(self, alias_kind, ctrl, regime, sw, n):
        err_kind = self.r.choice(["explicit", "metamethod", "frozen_write", "bad_arith", "nested_inner_throw"])
        if err_kind == "nested_inner_throw":
            self.emit_selector(n, sw, regime, persist=False)
            self.add("local st = { boom = false, cnt = 0 }")
            self.add("local dummy = { boom = false, cnt = 0 }")
            self.add("local box = { dummy, st }")
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.boom = true"))
            with self.block("local function inner_work(outer)"):
                self.add("local s = 0")
                with self.block("for j = 1, 70 do"):
                    self.add('if st.boom and j == 62 then error("inner_boom") end')
                    self.add("s = (s + j) % 1000003")
                    self.add("st.cnt = st.cnt + 1")
                self.add("return s")
            self.add("local acc, ok_c, err_c = 0, 0, 0")
            outer_lim = min(n, 100)
            clear_at = min(outer_lim, sw + 6)
            with self.block(f"for i = 1, {outer_lim} do"):
                self.emit_side_branch("i", "acc", ctrl == "side_branch")
                invoke("sel[i]")
                self.add(f"if i == {clear_at} then st.boom = false end")
                self.add("local ok, v = pcall(inner_work, i)")
                self.add("if ok then ok_c = ok_c + 1; acc = (acc + v) % 1000003 else err_c = err_c + 1 end")
            self.add("local l1, i1, p1, c1 = obs_tbl(st)")
            self.add("print(acc, ok_c, err_c, st.cnt, l1, i1, p1, c1, tostring({}))")
            return
        use_xpcall = self.chance(.4)
        self.emit_selector(n, sw, regime, persist=False)
        self.add("local state = { flag = false, v = 1, n = 0 }")
        self.add("local dummy = { flag = false, v = 1, n = 0 }")
        self.add("local box = { dummy, state }")
        self.add("local eh_st = { n = 0 }")
        self.add("local function eh(e) eh_st.n = eh_st.n + 1; state.n = state.n + 1; return type(e) end")

        if err_kind == "frozen_write":
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"if not table.isfrozen({u}) then table.freeze({u}) end"))
            with self.block("local function work(st, i)"):
                self.add("st.v = st.v + 1")
                self.add("return st.v + i")
        elif err_kind == "metamethod":
            self.add("local mm = { __add = function(a, b) if state.flag then error('mm_boom') end return a.v + b end }")
            self.add("local mo = setmetatable({ v = 5 }, mm)")
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.flag = true"))
            with self.block("local function work(st, i)"):
                self.add("local r = mo + i")
                self.add("st.n = st.n + 1")
                self.add("return r")
        elif err_kind == "bad_arith":
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f'{u}.v = "not_a_num"'))
            with self.block("local function work(st, i)"):
                self.add("return st.v + i")
        else:
            invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self.add(f"{u}.flag = true"))
            with self.block("local function inner_err(st, i)"):
                self.add('if st.flag then error("boom") end')
                self.add("return st.v + i")
            with self.block("local function work(st, i)"):
                self.add("return inner_err(st, i)")

        self.add("local acc, ok_cnt, err_cnt = 0, 0, 0")
        clear_after = self.chance(.5) and err_kind in ("explicit", "metamethod")
        clear_at = min(n, sw + 4)
        with self.block(f"for i = 1, {n} do"):
            self.emit_side_branch("i", "acc", ctrl == "side_branch")
            invoke("sel[i]")
            if clear_after:
                self.add(f"if i == {clear_at} then state.flag = false end")
            if use_xpcall:
                self.add("local ok, res = xpcall(work, eh, state, i)")
            else:
                self.add("local ok, res = pcall(work, state, i)")
            self.add("if ok then ok_cnt = ok_cnt + 1; acc = (acc + res) % 1000003 else err_cnt = err_cnt + 1 end")
        self.add("local l1, i1, p1, c1 = obs_tbl(state)")
        self.add("print(acc, ok_cnt, err_cnt, eh_st.n, l1, i1, p1, c1, tostring(state), tostring({}))")

    def _emit_named_mut(self, mut_op, u):
        """Emit a single mutation operation on target table `u`."""
        if mut_op == "widen_arr":
            self.add(f'{u}[2] = "wide"')
        elif mut_op == "widen_float":
            self.add(f"{u}[2] = 2.5")
        elif mut_op == "store_alias_arr":
            self.add(f"{u}[1] = 999")
        elif mut_op == "hstore_alias":
            self.add(f"{u}.y = 99")
        elif mut_op == "freeze_arr":
            self.add(f"if not table.isfrozen({u}) then table.freeze({u}) end")
        elif mut_op == "setmt_arr":
            self.add(f"setmetatable({u}, cmt)")
        elif mut_op == "remove_mt":
            self.add(f"setmetatable({u}, nil)")
        elif mut_op == "shrink_arr":
            self.add(f"if #{u} > 2 then table.remove({u}) end")
        elif mut_op == "del_hash":
            self.add(f"{u}.y = nil")
        elif mut_op == "rehash":
            self.add(f'for rk = 1, 16 do {u}["k" .. rk] = rk * 3 end')
        elif mut_op == "throw_flag":
            self.add(f"{u}.flag = true")
        elif mut_op == "swap_cb":
            self.add(f"{u}.f = f2")
        elif mut_op == "grid_deflate":
            self.add(f'local gr = {u}[1]; gr[2] = "defl"')
        else:
            self.add(f'{u}.s = string.encode("abcdefgh")')

    def _build_dual_mutate(self, alias_kind, ctrl, regime, sw, n):
        """Two distinct properties mutated at two switch points in one loop via inlined handlers/callees."""
        pool = [
            "widen_arr", "widen_float", "store_alias_arr", "hstore_alias",
            "freeze_arr", "setmt_arr", "shrink_arr", "del_hash", "rehash",
            "throw_flag", "swap_cb", "swap_str_tbl", "grid_deflate",
            "upval_alias_type", "global_alias_type",
        ]
        m1 = self.r.choice(pool)
        m2 = self.r.choice([m for m in pool if m != m1])
        # Bias strongly toward inlined handlers and callees.
        a1 = self.r.choice(["handler", "handler", "callee", "callee", "upvalue", alias_kind])
        a2 = self.r.choice(["handler", "handler", "callee", "callee", "upvalue", "local_alias"])
        dn = self.r.choice([220, 250, 280])
        sw1 = self.r.choice([10, 56, 58, 75, 114, 130, 155])
        gap = self.r.choice([0, 1, 2, 5, 25, 45, 70])
        sw2 = min(dn - 4, sw1 + gap)

        self.add("local sel1, sel2 = {}, {}")
        self.add(f"for i = 1, {dn} do sel1[i] = 1; sel2[i] = 1 end")
        self.add(f"sel1[{sw1}] = 2")
        self.add(f"sel2[{sw2}] = 2")
        if regime == "periodic":
            self.add(f"for i = {sw1}, {dn}, 17 do sel1[i] = 2 end")
            self.add(f"for i = {sw2}, {dn}, 19 do sel2[i] = 2 end")

        # Use int-lane arrays (1000..) so inline u[1] = 999 never widens during recording.
        self.add("local arr = { 1000, 2000, 3000, 4000, 5000, 6000 }")
        self.add("local d_arr = { 1000, 2000, 3000, 4000, 5000, 6000 }")
        self.add("local h = { x = 3, y = 7, z = 11, flag = false }")
        self.add("local d_h = { x = 3, y = 7, z = 11, flag = false }")
        self.add("local function mk_fn(k) local st = { c = k } return function(v) st.c = (st.c + 1) % 997; return v + st.c end end")
        self.add("local f1, f2 = mk_fn(1), mk_fn(40)")
        self.add('local cb = { f = f1, s = "hello" }')
        self.add('local d_cb = { f = f1, s = "hello" }')
        self.add("local g, d_g = {}, {}")
        self.add("for r = 1, 8 do g[r] = { 1000 + r, 2000 + r, 3000 + r }; d_g[r] = { 1000 + r, 2000 + r, 3000 + r } end")
        self.add("local hst = { hits = 0 }")
        self.add("local cmt = { __index = function() hst.hits = hst.hits + 1; return 77 end, __len = function() return 42 end }")
        self.add("_G.__mf_glob = 10")
        self.add("local d_glob = { __mf_glob = 10 }")
        # Closed-upvalue pair: one closure updates/reads via inline ustore, another mutates type via alias.
        with self.block("local function mk_uv_pair()"):
            self.add("local uv = 5")
            self.add("local function step_uv(k) if type(uv) == 'number' then uv = (uv + k) % 997; return uv else return #uv + k end end")
            self.add("local function mut_uv(nv) uv = nv end")
            self.add("return step_uv, mut_uv")
        self.add("local uv_step, uv_mut_real = mk_uv_pair()")
        self.add("local _, uv_mut_dummy = mk_uv_pair()")
        self.add("local uv_box = { { fn = uv_mut_dummy }, { fn = uv_mut_real } }")

        def box_for(m, bname):
            if m in ("widen_arr", "widen_float", "store_alias_arr", "freeze_arr", "setmt_arr", "shrink_arr"):
                self.add(f"local {bname} = {{ d_arr, arr }}")
                return "arr"
            if m in ("del_hash", "rehash", "throw_flag", "hstore_alias"):
                self.add(f"local {bname} = {{ d_h, h }}")
                return "h"
            if m == "grid_deflate":
                self.add(f"local {bname} = {{ d_g, g }}")
                return "g"
            if m == "upval_alias_type":
                self.add(f"local {bname} = uv_box")
                return "uv"
            if m == "global_alias_type":
                self.add(f"local {bname} = {{ d_glob, _G }}")
                return "glob"
            self.add(f"local {bname} = {{ d_cb, cb }}")
            return "cb"

        t1 = box_for(m1, "box1")
        t2 = box_for(m2, "box2")

        def emit_dual_mut(m, u):
            if m == "upval_alias_type":
                self.add(f'{u}.fn("uv_str")')
            elif m == "global_alias_type":
                self.add(f'{u}.__mf_glob = "glob_str"')
            else:
                self._emit_named_mut(m, u)

        def pre_for(tname, m):
            # Live inline same-lane store inside the inlined handler/callee so the
            # trace body always contains an inlined store with alias disambiguation.
            if m in ("store_alias_arr", "hstore_alias", "freeze_arr"):
                return None
            if tname == "arr":
                return lambda u: self.add(f"{u}[5] = 4321")
            if tname == "h":
                return lambda u: self.add(f"{u}.z = 29")
            return None

        inv1 = self.emit_alias_setup(
            a1, "box1", lambda u: emit_dual_mut(m1, u),
            guard_two=(m1 not in ("store_alias_arr", "hstore_alias")),
            suffix="_1",
            pre_mut_fn=pre_for(t1, m1),
        )
        inv2 = self.emit_alias_setup(
            a2, "box2", lambda u: emit_dual_mut(m2, u),
            guard_two=(m2 not in ("store_alias_arr", "hstore_alias")),
            suffix="_2",
            pre_mut_fn=pre_for(t2, m2),
        )

        need_pcall = ("freeze_arr" in (m1, m2)) or ("throw_flag" in (m1, m2))
        uses_str = ("swap_str_tbl" in (m1, m2))
        uses_uv = ("upval_alias_type" in (m1, m2))
        uses_glob = ("global_alias_type" in (m1, m2))
        with self.block("local function body_step(i)"):
            if "throw_flag" in (m1, m2):
                self.add("if h.flag then error('dual_boom') end")
            self.add("arr[1] = 1000 + (i % 97)")
            self.add("h.x = (h.x + 1) % 997")
            inv1("sel1[i]")
            self.add("local a1v = arr[1]")
            self.add("local a2v = arr[2]")
            self.add('local an = a1v + (type(a2v) == "number" and math.floor(a2v * 4) or (type(a2v) == "string" and #a2v or 5))')
            self.add("local hv = (h.x or 0) + (h.y or 13) + (h.z or 0)")
            self.add("local fn = cb.f")
            self.add("local fv = fn(i % 7)")
            inv2("sel2[i]")
            self.add("local a1v_post = arr[1]")
            self.add("local hv_post = (h.y or 17)")
            self.add("local gv = g[1][2]")
            self.add('local gn = type(gv) == "number" and gv or #gv')
            extra = ""
            if uses_str:
                self.add("local sv = cb.s")
                self.add("local sn = #sv")
                extra += " + sn"
            if uses_uv:
                self.add("local uv_r = uv_step(i % 5)")
                extra += " + uv_r"
            if uses_glob:
                self.add('local gl_v = _G.__mf_glob; local gl_n = type(gl_v) == "number" and gl_v or #gl_v')
                self.add('if type(_G.__mf_glob) == "number" then _G.__mf_glob = (_G.__mf_glob + 1) % 997 end')
                extra += " + gl_n"
            self.add(f"return (an + a1v_post + hv + hv_post + fv + gn{extra}) % 1000003")

        # Keep 6 carried locals live across guards & inlined frames to stress delta snapshots.
        self.add("local acc, err_cnt = 0, 0")
        self.add("local s1, s2, s3, s4, s5, s6 = 1, 2, 3, 4, 5, 6")
        with self.block(f"for i = 1, {dn} do"):
            self.emit_side_branch("i", "acc", ctrl == "side_branch")
            if need_pcall:
                self.add("local ok, r = pcall(body_step, i)")
                self.add("if ok then acc = (acc + r) % 1000003; s1 = (s1 + r) % 997 else err_cnt = err_cnt + 1; s2 = (s2 + 7) % 997 end")
            else:
                # Inline directly into loop (no #arr, no new_table) so inv1/inv2 truly inline!
                self.add("arr[1] = 1000 + (i % 97)")
                self.add("h.x = (h.x + 1) % 997")
                self.add("s1 = (s1 + i) % 997")
                inv1("sel1[i]")
                self.add("local a1v = arr[1]")
                self.add("local a2v = arr[2]")
                self.add('local an = a1v + (type(a2v) == "number" and math.floor(a2v * 4) or (type(a2v) == "string" and #a2v or 5))')
                self.add("s2 = (s2 + an) % 997")
                self.add("local hv = (h.x or 0) + (h.y or 13) + (h.z or 0)")
                self.add("s3 = (s3 + hv) % 997")
                self.add("local fn = cb.f")
                self.add("local fv = fn(i % 7)")
                self.add("s4 = (s4 + fv) % 997")
                inv2("sel2[i]")
                self.add("local a1v_post = arr[1]")
                self.add("local hv_post = (h.y or 17)")
                self.add("local gv = g[1][2]")
                self.add('local gn = type(gv) == "number" and gv or #gv')
                self.add("s5 = (s5 + a1v_post + hv_post) % 997")
                self.add("s6 = (s6 + gn) % 997")
                extra = ""
                if uses_str:
                    self.add("local sv = cb.s")
                    extra += " + #sv"
                if uses_uv:
                    self.add("local uv_r = uv_step(i % 5)")
                    extra += " + uv_r"
                if uses_glob:
                    self.add('local gl_v = _G.__mf_glob; local gl_n = type(gl_v) == "number" and gl_v or #gl_v')
                    self.add('if type(_G.__mf_glob) == "number" then _G.__mf_glob = (_G.__mf_glob + 1) % 997 end')
                    extra += " + gl_n"
                self.add(f"acc = (acc + an + a1v_post + hv + hv_post + fv + gn{extra}) % 1000003")
        self.add("local oid = tostring({})")
        self.add("local l1, i1, p1, c1 = obs_tbl(arr)")
        self.add("local l2, i2, p2, c2 = obs_tbl(h)")
        self.add("local l3, i3, p3, c3 = obs_tbl(g)")
        self.add("print(acc, err_cnt, hst.hits, s1, s2, s3, s4, s5, s6, tostring(_G.__mf_glob), oid, l1, i1, p1, c1, l2, i2, p2, c2, l3, i3, tostring({}))")

    def _build_inlined_nest(self, alias_kind, ctrl, regime, sw, n):
        """Nested loops where mutations happen inside the inner loop (and optionally outer too) via inlined handlers/callees."""
        nest_mode = self.r.choice(["inner_inlined_mut", "inner_and_outer_dual", "inner_carried_callee"])
        outer_n = self.r.choice([55, 70, 90])
        inner_n = self.r.choice([16, 24, 48])
        total_steps = outer_n * inner_n
        # Switch inside the inner loop after both inner and outer have warmed up.
        sw_step = self.r.choice([
            min(total_steps - 2, max(2, inner_n * 2 + 5)),
            min(total_steps - 2, max(2, 57)),
            min(total_steps - 2, max(2, total_steps // 2 + 7)),
            min(total_steps - 2, max(2, (total_steps * 3) // 4 + 3)),
        ])
        a_in = self.r.choice(["handler", "handler", "callee", "callee", "upvalue", alias_kind])

        if nest_mode == "inner_carried_callee":
            self.add("local isel = {}")
            self.add(f"for k = 1, {total_steps} do isel[k] = 1 end")
            self.add(f"isel[{sw_step}] = 2")
            self.add("local function mk_c(base) local st = { n = base } return function(x) st.n = (st.n + x) % 997; return st.n end end")
            self.add("local f1, f2 = mk_c(3), mk_c(71)")
            self.add("local cbox = { { f = f1, tag = 1 }, { f = f1, tag = 2 } }")
            inv = self.emit_alias_setup(a_in, "cbox", lambda u: self.add(f"{u}.f = f2"), guard_two=True)
            self.add("local f, g = f1, f2")
            self.add("local acc, step = 0, 0")
            with self.block(f"for i = 1, {outer_n} do"):
                self.add("local outer_fn = cbox[2].f")
                self.add("acc = (acc + outer_fn(i)) % 1000003")
                with self.block(f"for j = 1, {inner_n} do"):
                    self.add("step = step + 1")
                    self.add("local s = isel[step]")
                    self.add("acc = (acc + f(j) + cbox[2].f(j)) % 1000003")
                    inv("s")
                    self.add("if s == 2 then f, g = g, f end")
                self.add("acc = (acc + f(i) + cbox[2].f(1)) % 1000003")
            self.add("print(acc, f(1), g(1), cbox[2].f(1), tostring({}))")
            return

        pool = [
            "widen_arr", "widen_float", "store_alias_arr", "hstore_alias",
            "setmt_arr", "shrink_arr", "del_hash", "rehash", "swap_cb",
            "freeze_arr", "grid_deflate",
        ]
        m_in = self.r.choice(pool)
        m_out = self.r.choice([m for m in pool if m != m_in]) if nest_mode == "inner_and_outer_dual" else None
        sw_out = self.r.choice([10, 45, 57, min(outer_n - 2, 65)])

        self.add("local isel = {}")
        self.add(f"for k = 1, {total_steps} do isel[k] = 1 end")
        self.add(f"isel[{sw_step}] = 2")
        if m_out is not None:
            self.add("local osel = {}")
            self.add(f"for k = 1, {outer_n} do osel[k] = 1 end")
            self.add(f"osel[{sw_out}] = 2")

        self.add("local arr = { 1000, 2000, 3000, 4000, 5000, 6000 }")
        self.add("local d_arr = { 1000, 2000, 3000, 4000, 5000, 6000 }")
        self.add("local h = { x = 3, y = 7, z = 11, flag = false }")
        self.add("local d_h = { x = 3, y = 7, z = 11, flag = false }")
        self.add("local function mk_fn(k) local st = { c = k } return function(v) st.c = (st.c + 1) % 997; return v + st.c end end")
        self.add("local f1, f2 = mk_fn(1), mk_fn(40)")
        self.add('local cb = { f = f1, s = "hello" }')
        self.add('local d_cb = { f = f1, s = "hello" }')
        self.add("local g, d_g = {}, {}")
        self.add("for r = 1, 8 do g[r] = { 1000 + r, 2000 + r, 3000 + r }; d_g[r] = { 1000 + r, 2000 + r, 3000 + r } end")
        self.add("local hst = { hits = 0 }")
        self.add("local cmt = { __index = function() hst.hits = hst.hits + 1; return 77 end, __len = function() return 42 end }")

        def box_for(m, bname):
            if m in ("widen_arr", "widen_float", "store_alias_arr", "freeze_arr", "setmt_arr", "shrink_arr"):
                self.add(f"local {bname} = {{ d_arr, arr }}")
                return "arr"
            if m in ("del_hash", "rehash", "throw_flag", "hstore_alias"):
                self.add(f"local {bname} = {{ d_h, h }}")
                return "h"
            if m == "grid_deflate":
                self.add(f"local {bname} = {{ d_g, g }}")
                return "g"
            self.add(f"local {bname} = {{ d_cb, cb }}")
            return "cb"

        t_in = box_for(m_in, "box_in")
        pre_in = None
        if m_in not in ("store_alias_arr", "hstore_alias", "freeze_arr"):
            if t_in == "arr":
                pre_in = lambda u: self.add(f"{u}[5] = 4321")
            elif t_in == "h":
                pre_in = lambda u: self.add(f"{u}.z = 29")

        inv_in = self.emit_alias_setup(
            a_in, "box_in", lambda u: self._emit_named_mut(m_in, u),
            guard_two=(m_in not in ("store_alias_arr", "hstore_alias")),
            suffix="_in",
            pre_mut_fn=pre_in,
        )
        inv_out = None
        if m_out is not None:
            a_out = self.r.choice(["handler", "callee", "upvalue", "local_alias"])
            box_for(m_out, "box_out")
            inv_out = self.emit_alias_setup(
                a_out, "box_out", lambda u: self._emit_named_mut(m_out, u),
                guard_two=(m_out not in ("store_alias_arr", "hstore_alias")),
                suffix="_out",
            )

        need_pcall = (m_in == "freeze_arr") or (m_out == "freeze_arr")
        if need_pcall:
            with self.block("local function inner_write(i, j, s)"):
                self.add("arr[1] = 1000 + ((i + j) % 97)")
                inv_in("s")
                self.add("return arr[1]")
            if inv_out is not None:
                with self.block("local function outer_mut(s)"):
                    inv_out("s")
                    self.add("return 1")

        self.add("local acc, err_cnt, step = 0, 0, 0")
        with self.block(f"for i = 1, {outer_n} do"):
            # Outer pre-read before inner loop (tests outer assumption invalidated inside inner loop)
            self.add("local pre_a2 = arr[2]")
            self.add("local pre_hy = h.y or 13")
            self.add('acc = (acc + (type(pre_a2) == "number" and math.floor(pre_a2) or #pre_a2) + pre_hy) % 1000003')
            with self.block(f"for j = 1, {inner_n} do"):
                self.add("step = step + 1")
                if need_pcall:
                    self.add("local ok, wv = pcall(inner_write, i, j, isel[step])")
                    self.add("if ok then acc = (acc + wv) % 1000003 else err_cnt = err_cnt + 1 end")
                else:
                    self.add("arr[1] = 1000 + ((i + j) % 97)")
                    inv_in("isel[step]")
                self.add("local a1v = arr[1]")
                self.add("local a2v = arr[2]")
                self.add('local an = a1v + (type(a2v) == "number" and math.floor(a2v * 4) or (type(a2v) == "string" and #a2v or 5))')
                self.add("local hv = (h.x or 0) + (h.y or 13) + (h.z or 0)")
                self.add("local fv = cb.f(j % 7)")
                self.add("local gv = g[1][2]")
                self.add('local gn = type(gv) == "number" and gv or #gv')
                self.add("acc = (acc + an + hv + fv + gn) % 1000003")
            if inv_out is not None:
                if need_pcall:
                    self.add("local ok_o = pcall(outer_mut, osel[i])")
                    self.add("if not ok_o then err_cnt = err_cnt + 1 end")
                else:
                    inv_out("osel[i]")
            # Outer post-read after inner loop (tests inner->outer state & loop-done bridge)
            self.add("local post_a2 = arr[2]")
            self.add("local post_hy = h.y or 19")
            self.add('acc = (acc + (type(post_a2) == "number" and math.floor(post_a2) or #post_a2) + post_hy + cb.f(i % 5)) % 1000003')
        self.add("local oid = tostring({})")
        self.add("local l1, i1, p1, c1 = obs_tbl(arr)")
        self.add("local l2, i2, p2, c2 = obs_tbl(h)")
        self.add("local l3, i3, p3, c3 = obs_tbl(g)")
        self.add("print(acc, err_cnt, hst.hits, oid, l1, i1, p1, c1, l2, i2, p2, c2, l3, i3, tostring({}))")

    def _build_compound(self, alias_kind, ctrl, regime, sw, n):
        """Multi-trace linked/sibling/nested loop with late aliased mutation (outer or inner)."""
        nested_silent = self.chance(.65)
        mutate_in_inner = nested_silent and self.chance(.5)
        outer_n = self.r.choice([80, 100, 120]) if nested_silent else self.r.choice([220, 300])
        inner_n = self.r.choice([12, 32, 64]) if nested_silent else 1
        sw_c = min(outer_n, max(2, sw if sw <= outer_n else outer_n // 2 + 12))
        mut_op = self.r.choice([
            "widen_arr", "freeze_arr", "setmt_arr", "del_hash", "rehash",
            "swap_cb", "shrink_arr", "swap_str_tbl", "throw_flag",
        ])
        if mutate_in_inner:
            total = outer_n * inner_n
            sw_in = min(total - 1, max(2, (sw_c - 1) * inner_n + (inner_n // 2)))
            self.add("local isel = {}")
            self.add(f"for k = 1, {total} do isel[k] = 1 end")
            self.add(f"isel[{sw_in}] = 2")
        else:
            self.emit_selector(outer_n, sw_c, regime, persist=False)
        self.add("local arr = { 1000, 2000, 3000, 4000, 5000, 6000 }")
        self.add("local d_arr = { 1000, 2000, 3000, 4000, 5000, 6000 }")
        self.add("local h = { x = 3, y = 7, z = 11, flag = false }")
        self.add("local d_h = { x = 3, y = 7, z = 11, flag = false }")
        self.add("local function mk_fn(k) local st = { c = k } return function(v) st.c = (st.c + 1) % 997; return v + st.c end end")
        self.add("local f1, f2 = mk_fn(1), mk_fn(40)")
        self.add('local cb = { f = f1, s = "hello" }')
        self.add('local d_cb = { f = f1, s = "hello" }')
        self.add("local cmt = { __index = function() return 77 end, __len = function() return 42 end }")
        if mut_op in ("widen_arr", "freeze_arr", "setmt_arr", "shrink_arr"):
            self.add("local box = { d_arr, arr }")
        elif mut_op in ("del_hash", "rehash", "throw_flag"):
            self.add("local box = { d_h, h }")
        else:
            self.add("local box = { d_cb, cb }")

        invoke = self.emit_alias_setup(alias_kind, "box", lambda u: self._emit_named_mut(mut_op, u))
        avoid_len = alias_kind in ("handler", "callee", "upvalue")
        with self.block("local function step_work(i, j)"):
            self.add("if h.flag then error('compound_boom') end")
            self.add("local idx = ((i + j) % 4) + 1")
            self.add("local av = arr[idx]")
            self.add('local an = type(av) == "number" and av or (type(av) == "string" and #av or 5)')
            self.add("local hv = (h.x or 0) + (h.y or 13)")
            self.add("local fn = cb.f")
            self.add("local fv = fn(idx)")
            self.add("local sv = cb.s")
            self.add("local sn = #sv")
            if mut_op == "freeze_arr":
                self.add("arr[1] = 1000 + ((i + j) % 97)")
            if avoid_len:
                self.add("if (i + j) % 2 == 0 then return an + hv + fv + sn else return an * 2 + hv + sn end")
            else:
                self.add("if (i + j) % 2 == 0 then return an + hv + fv + sn + #arr else return an * 2 + hv + sn end")

        self.add("local acc, err_cnt, step = 0, 0, 0")
        with self.block(f"for i = 1, {outer_n} do"):
            if nested_silent:
                with self.block(f"for j = 1, {inner_n} do"):
                    self.add("step = step + 1")
                    if mut_op in ("freeze_arr", "throw_flag"):
                        self.add("local ok, r = pcall(step_work, i, j)")
                        self.add("if ok then acc = (acc + r) % 1000003 else err_cnt = err_cnt + 1 end")
                    else:
                        self.add("acc = (acc + step_work(i, j)) % 1000003")
                    if mutate_in_inner:
                        invoke("isel[step]")
            else:
                if mut_op in ("freeze_arr", "throw_flag"):
                    self.add("local ok, r = pcall(step_work, i, 1)")
                    self.add("if ok then acc = (acc + r) % 1000003 else err_cnt = err_cnt + 1 end")
                else:
                    self.add("acc = (acc + step_work(i, 1)) % 1000003")
            if not mutate_in_inner:
                invoke("sel[i]")
        self.add("local oid = tostring({})")
        self.add("local l1, i1, p1, c1 = obs_tbl(arr)")
        self.add("local l2, i2, p2, c2 = obs_tbl(h)")
        self.add("print(acc, err_cnt, oid, l1, i1, p1, c1, l2, i2, p2, c2, tostring({}))")


class Regions(Program):
    """Short branchy nested loops and callees with multi-phase regime shifts.

    Designed to make trace regions, exit-side chains, glue bursts, and silent
    sets form, promote, get demoted by phase changes or disuse, and re-form.
    """

    def build(self):
        self.add("local t = { 3, 1, 4, 1, 5, 9, 2, 6, 5, 3, 5, 8 }")
        self.add("local p = {} for i = 1, 32 do p[i] = (i % 3 == 0) end")
        self.add("local h = { a = 1, b = 2, c = 3, m = 0 }")
        self.add("local x, c, f = 0, 0, 0.0")
        outer_n = self.r.choice([600, 900, 1200, 1800, 2500])
        inner_n = self.r.choice([2, 3, 4, 5, 8])
        phase1 = self.r.choice([outer_n // 4, outer_n // 3, 200, 350])
        phase2 = self.r.choice([outer_n // 2, (outer_n * 2) // 3, min(outer_n - 50, phase1 + 250)])
        p_mod1 = self.r.choice([2, 3, 4, 5, 7])
        p_mod2 = self.r.choice([3, 5, 7, 11])
        use_repeat = self.chance(.65)
        use_while = self.chance(.45)
        use_flip_bool = self.chance(.75)
        use_second_helper = self.chance(.5)
        use_pcall = self.chance(.25)
        use_type_shift = self.chance(.35)
        use_mt_call = self.chance(.25)

        if use_second_helper:
            with self.block("local function h2(r, y)"):
                self.add(f"local s = y")
                with self.block(f"for k = 1, {self.r.choice([2, 3, 4])} do"):
                    self.add(f"if (r + k) % {p_mod2} == 0 then break end")
                    self.add("s = (s + t[(k % 12) + 1]) % 2003")
                    if self.chance(.5):
                        self.add("h.a = (h.a + k) % 997")
                self.add("return s")

        if use_mt_call:
            self.add("local mt_o = setmetatable({ v = 1 }, { __call = function(o, k) o.v = (o.v + k) % 997; return o.v end })")

        with self.block("local function g(r, x0)"):
            self.add("local lx = x0")
            with self.block(f"for i = 1, {inner_n} do"):
                if use_repeat:
                    rep_lim = self.r.choice([2, 3, 4])
                    with self.block("do"):
                        self.add("local w = 0")
                        with self.block("repeat", f"until w >= {rep_lim}"):
                            self.add("w = w + 1")
                            self.add(f"if (i * r) % {p_mod1} == 1 then break end")
                            self.add("lx = (lx * 3 + i) % 1009")
                    if self.chance(.6):
                        with self.block("do"):
                            self.add("local w = 0")
                            with self.block("repeat", f"until w >= {rep_lim}"):
                                self.add("w = w + 1")
                                self.add(f"if r % {p_mod2} < {self.r.choice([2, 3])} then break end")
                                self.add("lx = lx + t[(i % 12) + 1]")
                if use_while:
                    w_lim = self.r.choice([2, 3, 4])
                    self.add("local ww = 0")
                    with self.block(f"while ww < {w_lim} do"):
                        self.add("ww = ww + 1")
                        self.add(f"if (r + ww) % {p_mod1} == 0 then break end")
                        self.add("lx = (lx + t[((i + ww) % 12) + 1]) % 2003")
                if not use_repeat and not use_while:
                    self.add(f"if (i + r) % {p_mod1} == 0 then lx = lx + t[(i % 12) + 1] else lx = lx + 1 end")
                    self.add("if i % 2 == 0 then lx = lx + t[(i % 12) + 1] else lx = lx + 2 end")
                if use_flip_bool:
                    self.add("p[i] = not p[i]")
                    if self.chance(.4):
                        self.add("if p[i] then lx = lx + 1 else lx = lx + 2 end")
                if use_second_helper and self.chance(.5):
                    self.add("lx = h2(r + i, lx)")
                if use_mt_call and self.chance(.5):
                    self.add("lx = (lx + mt_o(i)) % 2003")
            self.add("return lx")

        if use_pcall:
            with self.block("local function g_wrap(r, x0)"):
                self.add(f"if r == {phase1} or r == {phase2} then error('phase') end")
                self.add("return g(r, x0)")

        with self.block(f"for r = 1, {outer_n} do"):
            arg_mod = self.r.choice([1, 2, 3, 4, 5])
            arg_expr = f"(r % {arg_mod} == 0 and x or 1)"
            if use_pcall:
                self.add(f"local ok, v = pcall(g_wrap, r, {arg_expr})")
                self.add("if ok then x = (x + v) % 2003 else c = c + 1 end")
            else:
                self.add(f"local v = g(r, {arg_expr})")
                # Multi-phase regime shifts: warm up -> phase1 shift -> phase2 shift (demote & re-promote!)
                self.add(f"if r > {phase1} and r <= {phase2} then")
                self.add(f"  if r % {p_mod1} == 0 then x = (x + v) % 2003 else c = (c + v) % 2003 end")
                self.add(f"elseif r > {phase2} then")
                self.add("  x = (x + v) % 2003")
                if use_type_shift:
                    self.add("  f = f + (v % 7) * 0.25")
                self.add("else")
                self.add(f"  if r % {p_mod2} == 0 then x = (x + v) % 2003 end")
                self.add("end")
            if use_second_helper:
                self.add(f"if r % {p_mod2} == 1 then c = (c + h2(r, c)) % 2003 end")
            if self.chance(.3):
                self.add(f"if r == {phase1} then h.m = 1 elseif r == {phase2} then h.m = 2 end")
        self.add("local ps = 0 for i = 1, 32 do if p[i] then ps = ps + i end end")
        self.add("print(x, c, f, h.a, h.m, ps, tostring({}))")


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
    "mutate": Mutate,
    "regions": Regions,
}


def generate(shape, seed):
    """The program for (shape, seed). The same pair always gives the same text."""
    return SHAPES[shape](random.Random(f"{shape}/{seed}")).source()


OPTIONAL_TRACE_FLAGS = (
    "--trace-hotloop",
    "--trace-barren-budget",
    "--trace-promote-after",
    "--trace-freeze-windows",
    "--trace-resident-disuse",
    "--trace-hotexit",
)

_SUPPORTED_FLAGS_CACHE = {}


def probe_supported_flags(binary):
    """Probe which optional region-churn trace CLI flags `binary` accepts."""
    key = os.path.abspath(binary)
    cached = _SUPPORTED_FLAGS_CACHE.get(key)
    if cached is not None:
        return cached
    found = set()
    for flag in OPTIONAL_TRACE_FLAGS:
        try:
            p = subprocess.run([binary, flag, "2", "-e", ""], capture_output=True, timeout=5)
            if p.returncode == 0:
                found.add(flag)
        except (OSError, subprocess.TimeoutExpired):
            pass
    res = frozenset(found)
    _SUPPORTED_FLAGS_CACHE[key] = res
    return res


def shared_supported_flags(binaries):
    """Intersection of optional CLI flags accepted by every binary in `binaries`."""
    if not binaries:
        return frozenset()
    acc = None
    for b in binaries:
        s = probe_supported_flags(b)
        acc = s if acc is None else (acc & s)
    return acc or frozenset()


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


def random_configs(shape, seed, count=4, supported=frozenset()):
    """Draw `count` deterministic random JIT/trace flag combinations per seed.

    Biased toward low hot/promote/silent/barren/disuse thresholds and flag
    combinations that make regions form, get demoted, and re-form frequently.
    """
    rng = random.Random(f"{shape}/{seed}/configs")
    out = {}
    for idx in range(count):
        profile = rng.choices(
            ["region_churn", "tight_limits", "flag_ablation"],
            weights=[50, 25, 25],
            k=1,
        )[0]
        use_native = True if profile == "flag_ablation" else (rng.random() < 0.85)
        flags = list(R.TIERS["jit"] if use_native else R.TIERS["trace"])

        if profile == "region_churn":
            flags += ["--trace-hotguard", str(rng.choice([1, 1, 2, 2, 3, 4, 6, 10]))]
            flags += ["--trace-silent-budget", str(rng.choice([0, 1, 1, 2, 2, 3, 4, 6, 8, 16, 64]))]
            if "--trace-hotloop" in supported and rng.random() < 0.85:
                flags += ["--trace-hotloop", str(rng.choice([2, 4, 6, 8, 12, 20, 56]))]
            if "--trace-barren-budget" in supported and rng.random() < 0.85:
                flags += ["--trace-barren-budget", str(rng.choice([1, 1, 2, 2, 3, 4, 8, 16, 64]))]
            if "--trace-promote-after" in supported and rng.random() < 0.85:
                flags += ["--trace-promote-after", str(rng.choice([1, 1, 2, 2, 3, 4]))]
            if "--trace-freeze-windows" in supported and rng.random() < 0.8:
                flags += ["--trace-freeze-windows", str(rng.choice([1, 1, 2]))]
            if "--trace-resident-disuse" in supported and rng.random() < 0.8:
                flags += ["--trace-resident-disuse", str(rng.choice([1, 2, 4, 8, 16, 64]))]
            if "--trace-hotexit" in supported and rng.random() < 0.8:
                flags += ["--trace-hotexit", str(rng.choice([1, 2, 3, 5, 10]))]
            if rng.random() < 0.6:
                flags += ["--trace-max-records", str(rng.choice([2, 3, 4, 6, 8, 12, 24]))]
            if rng.random() < 0.5:
                flags += ["--trace-max-slots", str(rng.choice([12, 16, 24, 32, 64, 128]))]
            if rng.random() < 0.45:
                flags += ["--trace-max-depth", str(rng.choice([1, 2, 3]))]
            if rng.random() < 0.45:
                flags += ["--trace-max-length", str(rng.choice([40, 60, 80, 120, 240]))]
        elif profile == "tight_limits":
            flags += ["--trace-hotguard", str(rng.choice([1, 2, 3, 5, 10]))]
            flags += ["--trace-silent-budget", str(rng.choice([1, 2, 4, 8, 32]))]
            flags += ["--trace-max-records", str(rng.choice([1, 2, 3, 4, 6, 8, 12]))]
            flags += ["--trace-max-slots", str(rng.choice([8, 12, 16, 24, 32, 64]))]
            flags += ["--trace-max-depth", str(rng.choice([1, 2, 3]))]
            flags += ["--trace-max-length", str(rng.choice([30, 40, 60, 80, 120]))]
            if "--trace-hotloop" in supported and rng.random() < 0.7:
                flags += ["--trace-hotloop", str(rng.choice([3, 6, 12, 24]))]
            if "--trace-barren-budget" in supported and rng.random() < 0.7:
                flags += ["--trace-barren-budget", str(rng.choice([1, 2, 4, 8]))]
            if "--trace-promote-after" in supported and rng.random() < 0.7:
                flags += ["--trace-promote-after", str(rng.choice([1, 2, 4]))]
            if "--trace-resident-disuse" in supported and rng.random() < 0.6:
                flags += ["--trace-resident-disuse", str(rng.choice([1, 3, 8, 32]))]
            if "--trace-hotexit" in supported and rng.random() < 0.6:
                flags += ["--trace-hotexit", str(rng.choice([1, 2, 4, 10]))]
        else:
            # flag_ablation: always toggle at least one --jit-no-* / --trace-no-opt switch
            flags += ["--trace-hotguard", str(rng.choice([1, 1, 2, 3, 8, 50]))]
            flags += ["--trace-silent-budget", str(rng.choice([0, 1, 2, 4, 16, 4096]))]
            if "--trace-hotloop" in supported and rng.random() < 0.7:
                flags += ["--trace-hotloop", str(rng.choice([2, 4, 8, 16, 56]))]
            if "--trace-barren-budget" in supported and rng.random() < 0.7:
                flags += ["--trace-barren-budget", str(rng.choice([1, 2, 4, 16, 64]))]
            if "--trace-promote-after" in supported and rng.random() < 0.6:
                flags += ["--trace-promote-after", str(rng.choice([1, 2]))]
            if rng.random() < 0.55:
                flags += ["--trace-max-records", str(rng.choice([2, 4, 6, 12]))]
            if rng.random() < 0.55:
                flags += ["--trace-max-slots", str(rng.choice([16, 24, 64]))]

        if use_native:
            ablate = []
            if rng.random() < (0.45 if profile == "flag_ablation" else 0.30):
                ablate.append("--jit-no-committed-exits")
            if rng.random() < (0.45 if profile == "flag_ablation" else 0.30):
                ablate.append("--jit-no-exit-side-native")
            if rng.random() < (0.35 if profile == "flag_ablation" else 0.20):
                ablate.append("--jit-no-loop-lane")
            if rng.random() < 0.15:
                ablate.append("--trace-no-opt")
            if profile == "flag_ablation" and not ablate:
                ablate.append(rng.choice([
                    "--jit-no-committed-exits",
                    "--jit-no-exit-side-native",
                    "--jit-no-loop-lane",
                ]))
            flags += ablate
        elif rng.random() < 0.25:
            flags.append("--trace-no-opt")

        out[f"cfg-{idx}"] = flags
    return out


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


def run_program_timed(mahina, flags, path, timeout):
    """((exit code, stdout, stderr), elapsed_sec); exit code is 'timeout' if expired."""
    t0 = time.monotonic()
    try:
        p = subprocess.run([mahina, *flags, path], capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return ("timeout", b"", b""), time.monotonic() - t0
    return (p.returncode, p.stdout, p.stderr), time.monotonic() - t0


def run_program(mahina, flags, path, timeout):
    """(exit code, stdout, stderr); the exit code is "timeout" if it hung."""
    res, _ = run_program_timed(mahina, flags, path, timeout)
    return res


def run_with_keyframe(mahina, flags, path, timeout, kf_path):
    """Run one mode, optionally capturing and hashing its final keyframe."""
    run_flags = [*flags, "--emit-keyframe", kf_path] if kf_path else flags
    res, elapsed = run_program_timed(mahina, run_flags, path, timeout)
    digest = read_keyframe_digest(kf_path) if res[0] == 0 else None
    if res[0] != 0 and kf_path and os.path.exists(kf_path):
        try:
            os.remove(kf_path)
        except OSError:
            pass
    return res, digest, elapsed


def compute_hang_timeout(t0_elapsed, timeout, hang_timeout=6.0, hang_mult=25.0):
    """Sensible per-mode hang limit once tier 0 has already finished in `t0_elapsed`."""
    if hang_timeout is None:
        return timeout
    return min(timeout, max(hang_timeout, t0_elapsed * hang_mult))


def check_detailed(shape, seed, binaries, out, with_variants, timeout, limit_flags=(),
                   check_keyframes=True, num_configs=0, supported_flags=frozenset(),
                   hang_timeout=6.0, hang_mult=25.0, include_base_tiers=True, source_file=None):
    """Run one program everywhere.

    Returns `(path, want, t0_elapsed, details)` where each entry of `details` is
    `(binary, mode, run_flags, got)`. When tier 0 finishes cleanly and a traced
    mode exceeds `compute_hang_timeout`, `got[0]` is `"hang"` (distinct from
    tier-0 `"timeout"` for slow programs).
    """
    if source_file is not None:
        path = source_file
    else:
        path = os.path.join(out, f"{shape}-{seed}.lua")
        with open(path, "w") as fh:
            fh.write(generate(shape, seed))
    modes = dict(R.TIERS) if include_base_tiers else {"t0": R.TIERS["t0"]}
    if with_variants:
        modes.update(variants(shape, seed))
    if num_configs > 0:
        modes.update(random_configs(shape, seed, count=num_configs, supported=supported_flags))
    kf_base = os.path.join(out, f".{shape}-{seed}") if check_keyframes else None
    want, want_kf, t0_elapsed = run_with_keyframe(
        binaries[0], modes["t0"], path, timeout, f"{kf_base}-0-t0.kf" if kf_base else None)
    mode_timeout = timeout if want[0] == "timeout" else compute_hang_timeout(
        t0_elapsed, timeout, hang_timeout=hang_timeout, hang_mult=hang_mult)
    details = []
    for n, binary in enumerate(binaries):
        for mode, flags in modes.items():
            if n == 0 and mode == "t0":
                continue
            run_flags = flags if mode == "t0" else [*flags, *limit_flags]
            kf_path = f"{kf_base}-{n}-{mode}.kf" if kf_base else None
            t_lim = timeout if mode == "t0" else mode_timeout
            got, got_kf, elapsed = run_with_keyframe(binary, run_flags, path, t_lim, kf_path)
            if got[0] == "timeout" and want[0] != "timeout":
                got = ("hang", b"",
                       f"hung: exceeded {t_lim:.1f}s (t0 finished in {t0_elapsed:.2f}s)".encode())
            # A program that raises must raise the same error everywhere. The
            # stderr of one that succeeds may carry diagnostics.
            same = got == want if want[0] != 0 else got[:2] == want[:2]
            if same and want[0] == 0 and check_keyframes and got_kf != want_kf:
                same = False
                got = (got[0], got[1], f"keyframe differs: t0={want_kf} got={got_kf}".encode())
            if not same:
                details.append((binary, mode, run_flags, got))
    # A program tier 0 can't finish in time has nothing to compare against.
    if source_file is None and not details and want[0] != "timeout":
        os.remove(path)
    return path, want, t0_elapsed, details


def check(shape, seed, binaries, out, with_variants, timeout, limit_flags=(), check_keyframes=True,
          num_configs=0, supported_flags=frozenset(), hang_timeout=6.0, hang_mult=25.0):
    """Run one program everywhere. Returns (path, tier 0's result, differences)."""
    path, want, _, details = check_detailed(
        shape, seed, binaries, out, with_variants, timeout, limit_flags=limit_flags,
        check_keyframes=check_keyframes, num_configs=num_configs,
        supported_flags=supported_flags, hang_timeout=hang_timeout, hang_mult=hang_mult)
    differences = [(binary, mode, got) for binary, mode, _, got in details]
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
    if rc == "hang":
        msg = stderr.decode(errors="replace").strip() if stderr else "hung"
        return f"HANG ({msg})"
    text = f"exit {rc}, stdout {stdout[:200]!r}"
    if stderr and (rc != 0 or stderr.startswith(b"keyframe differs:")):
        text += "\n        " + stderr.decode(errors="replace")[:600].strip().replace("\n", "\n        ")
    return text


def format_flags(flags):
    return " ".join(flags) if flags else "(tier 0)"


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0],
                                 epilog="shapes: " + ", ".join(SHAPES))
    ap.add_argument("seeds", nargs="?", type=seed_range, default=seed_range("0-199"),
                    metavar="FIRST-LAST", help="seeds to run, both ends included (default 0-199)")
    ap.add_argument("--shape", action="append", choices=list(SHAPES),
                    help="only programs of this shape (repeatable; default: every shape)")
    ap.add_argument("--file", metavar="LUA",
                    help="fuzz an existing Lua file across random configurations/variants instead of generating")
    ap.add_argument("--mahina", default=os.environ.get("MAHINA", DEFAULT_MAHINA))
    ap.add_argument("--also-mahina", action="append", default=[], metavar="BIN",
                    help="another binary that must agree (repeatable; use it for a Debug build)")
    ap.add_argument("--variants", action="store_true",
                    help="also run extra tiering and small recorder-limit settings, picked by the seed")
    ap.add_argument("--configs", type=int, default=0, metavar="N",
                    help="also run N random JIT/trace flag configurations per seed (region-churn biased)")
    ap.add_argument("--configs-only", action="store_true",
                    help="with --configs N, compare t0 directly against the N random configs (skip fixed trace/jit)")
    ap.add_argument("--trace-max-records", type=int, metavar="N",
                    help="override snapshot max_records for traced runs")
    ap.add_argument("--trace-max-slots", type=int, metavar="N",
                    help="override snapshot max_slots for traced runs")
    ap.add_argument("--trace-max-depth", type=int, metavar="N",
                    help="override snapshot max_depth for traced runs")
    ap.add_argument("--trace-max-length", type=int, metavar="N",
                    help="override max trace IR length for traced runs")
    ap.add_argument("--out", default=DEFAULT_OUT, help="where programs that differ are kept")
    ap.add_argument("--timeout", type=float, default=120, help="seconds before tier 0 counts as slow/unfinished")
    ap.add_argument("--hang-timeout", type=float, default=6.0, metavar="SEC",
                    help="minimum seconds before a traced mode counts as a HANG once tier 0 finishes (default 6.0)")
    ap.add_argument("--hang-mult", type=float, default=25.0, metavar="X",
                    help="traced mode hang limit scales as max(--hang-timeout, t0_sec * X) (default 25.0)")
    ap.add_argument("--no-keyframes", action="store_true",
                    help="skip --emit-keyframe byte-identity checks")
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
    supported = shared_supported_flags(binaries) if args.configs > 0 else frozenset()
    include_base = not (args.configs_only and args.configs > 0)

    ran = differing = hung = raised = unfinished = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        # A shape at a time, and a bounded number of programs queued.
        run_shapes = [os.path.splitext(os.path.basename(args.file))[0]] if args.file else shapes
        src_file = os.path.abspath(args.file) if args.file else None
        for shape in run_shapes:
            for start in range(args.seeds.start, args.seeds.stop, 256):
                chunk = range(start, min(start + 256, args.seeds.stop))
                results = pool.map(
                    lambda s: check_detailed(
                        shape, s, binaries, args.out, args.variants, args.timeout,
                        limit_flags=limit_flags, check_keyframes=not args.no_keyframes,
                        num_configs=args.configs, supported_flags=supported,
                        hang_timeout=args.hang_timeout, hang_mult=args.hang_mult,
                        include_base_tiers=include_base, source_file=src_file),
                    chunk,
                )
                for seed, (path, want, t0_elapsed, details) in zip(chunk, results):
                    ran += 1
                    raised += want[0] not in (0, "timeout")
                    if want[0] == "timeout":
                        unfinished += 1
                        print(f"SLOW/UNFINISHED {shape} seed {seed}: tier 0 exceeded {args.timeout:.1f}s, kept {path}", flush=True)
                    if details:
                        has_hang = any(got[0] == "hang" for _, _, _, got in details)
                        has_diff = any(got[0] != "hang" for _, _, _, got in details)
                        if has_hang:
                            hung += 1
                        if has_diff:
                            differing += 1
                        tag = "HANG+DIFF" if (has_hang and has_diff) else ("HANG" if has_hang else "DIFF")
                        print(f"{tag} {shape} seed {seed} (t0 {t0_elapsed:.2f}s), kept {path}", flush=True)
                        print(f"    t0: {describe(want)}", flush=True)
                        for binary, mode, run_flags, got in details:
                            print(f"    {mode} ({os.path.relpath(binary, ROOT)}) [flags: {format_flags(run_flags)}]: {describe(got)}", flush=True)
    modes = (len(R.TIERS) if include_base else 1) + (len(variants("", 0)) if args.variants else 0) + max(0, args.configs)
    failed = differing or hung or unfinished
    print(f"fuzz {'FAILED' if failed else 'ok'}: {ran} programs ({', '.join(run_shapes)}) "
          f"x {modes} modes x {len(binaries)} binaries, {differing} differ, "
          f"{hung} hung, {unfinished} slow/unfinished, {raised} end in a runtime error")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
