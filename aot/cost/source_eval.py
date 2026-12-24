"""Bounded partial evaluation of a closed Mahina chunk, with pluggable effects."""
from dataclasses import dataclass
from enum import Enum, auto
import json
import subprocess


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def parse(exe, source):
    require(0 < len(source) <= 32768 and b'\0' not in source, 'invalid source extent')
    result = subprocess.run([exe], input=source, capture_output=True, timeout=5)
    require(not result.returncode, 'Mahina parser/compiler rejected source')
    return json.loads(result.stdout)


def tag(node):
    return next(iter(node['data'].items()))


def integer(x):
    require(type(x) is int and abs(x) < 1 << 53, 'expected exact bounded integer')
    return x


class Builtin(Enum):
    arg = auto()
    tonumber = auto()
    math = auto()
    floor = auto()
    assertion = auto()
    output = auto()
    first = auto()
    input = auto()


@dataclass(eq=False)
class Table:
    items: list


@dataclass(eq=False)
class Cell:
    value: object
    mutable: bool = True


@dataclass(eq=False)
class Closure:
    body: dict
    captured: dict


@dataclass(frozen=True)
class Quotient:
    numerator: object
    divisor: int


class Returned(Exception):
    pass


def bind(env, names, values):
    require(len(names) == len(values), 'unsupported arity')
    for name, value in zip(names, values):
        require(name['attrib'] == 'none' and name['name'] != '_ENV', 'unsupported binding')
        env[name['name']] = Cell(value)


class Evaluator:
    def __init__(self):
        globals_ = {'arg': Builtin.arg, 'math': Builtin.math, 'tonumber': Builtin.tonumber,
                    'print': Builtin.output, 'assert': Builtin.assertion}
        self.env = {k: Cell(v, False) for k, v in globals_.items()}
        self.steps = 0
        self.depth = 0
        self.effects = None
        self.capture_budget = 16384

    def tick(self):
        self.steps += 1
        require(self.steps <= 50000, 'analysis budget exceeded')

    def invoke(self, fn, args):
        if fn is Builtin.assertion:
            require(len(args) == 1 and args[0] is True, 'unproven assertion')
            return True
        if fn is Builtin.tonumber:
            require(args == [Builtin.first], 'requires integer argument 1')
            return Builtin.input
        if fn is Builtin.floor:
            require(len(args) == 1 and isinstance(args[0], Quotient), 'unsupported floor')
            q = args[0]
            return self.binary('idiv', q.numerator, q.divisor)
        require(isinstance(fn, Closure), 'unknown call or visible effect')
        require(self.depth < 12, 'call depth exceeded')
        frame = fn.captured.copy()
        bind(frame, fn.body['params'], args)
        self.depth += 1
        try:
            self.block(fn.body['body'], frame)
        except Returned as result:
            return result.args[0]
        finally:
            self.depth -= 1
        raise ValueError('expected single return')

    def binary(self, op, a, b):
        if op == 'div':
            # Integral numerator bounded by 2^53; scaling by a power of two
            # is exact in binary64. Only floor may consume this result.
            require(integer(b) > 0 and not b & (b-1), 'inexact divisor')
            if type(a) is not int:
                require(self.effects and self.effects.exact_unsigned(a), 'invalid division operand')
            return Quotient(a, b)
        if type(a) is bool and type(b) is bool and op in ('eq', 'ne'):
            return (a == b) == (op == 'eq')
        if self.effects and (type(a) is not int or type(b) is not int):
            return self.effects.binary(op, a, b)
        integer(a)
        integer(b)
        if op == 'add': return integer(a+b)
        if op == 'sub': return integer(a-b)
        if op == 'mul': return integer(a*b)
        if op == 'mod' and b > 0: return a%b
        if op == 'idiv' and b > 0: return a//b
        if op == 'eq': return a == b
        if op == 'ne': return a != b
        if op == 'lt': return a < b
        if op == 'gt': return a > b
        if op == 'le': return a <= b
        if op == 'ge': return a >= b
        raise ValueError('unsupported arithmetic: '+op)

    def expr(self, node, env):
        self.tick()
        kind, x = tag(node)
        def ev(n): return self.expr(n, env)
        if kind == 'int': return integer(x)
        if kind == 'bool': return x
        if kind == 'name':
            require(x in env, 'unbound name: '+x)
            return env[x].value
        if kind == 'paren': return ev(x)
        if kind == 'field':
            require(ev(x['obj']) is Builtin.math and x['name'] == 'floor', 'unknown field')
            return Builtin.floor
        if kind == 'table':
            require(not self.effects and len(x) <= 66 and all('positional' in f for f in x), 'unsupported table')
            return Table([integer(ev(f['positional'])) for f in x])
        if kind == 'index':
            t, i = ev(x['obj']), integer(ev(x['key']))-1
            if t is Builtin.arg and i == 0: return Builtin.first
            require(isinstance(t, Table) and 0 <= i < len(t.items), 'missing dense lane')
            return self.effects.read(t, i) if self.effects else t.items[i]
        if kind == 'unary':
            a = ev(x['operand'])
            if x['op'] == 'neg': return -integer(a)
            if x['op'] == 'len' and isinstance(a, Table): return len(a.items)
            if x['op'] == 'not' and type(a) is bool: return not a
        if kind == 'binary':
            a, op = ev(x['lhs']), x['op']
            if op in ('or_', 'and_'):
                if a is Builtin.input and op == 'or_': return a
                require(type(a) is bool, 'unproven condition')
                return ev(x['rhs']) if a == (op == 'and_') else a
            return self.binary(op, a, ev(x['rhs']))
        if kind == 'call':
            return self.invoke(ev(x['callee']), [ev(arg) for arg in x['args']])
        raise ValueError('unsupported expression: '+kind)

    def block(self, block, env):
        def ev(n): return self.expr(n, env)
        for node in block:
            self.tick()
            kind, x = tag(node)
            if kind == 'local_function':
                body = x['body']
                require(not self.effects and not body['is_async'] and not body['is_vararg'] and
                        x['name'] != '_ENV', 'unsupported closure')
                self.capture_budget -= len(env)+1
                require(self.capture_budget >= 0, 'closure budget exceeded')
                env[x['name']] = Cell(Closure(body, {}))
                env[x['name']].value.captured = env.copy()
            elif kind == 'local':
                bind(env, x['names'], [ev(n) for n in x['values']])
            elif kind == 'call': ev(x)
            elif kind == 'return_':
                require(self.depth and len(x) == 1, 'unsupported return')
                raise Returned(ev(x[0]))
            elif kind == 'if_':
                for branch in x['branches']:
                    cond = ev(branch['cond'])
                    require(type(cond) is bool, 'unproven branch')
                    if cond:
                        self.block(branch['body'], env.copy())
                        break
                else:
                    self.block(x['else_body'] or [], env.copy())
            elif kind == 'numeric_for':
                start, stop = integer(ev(x['start'])), integer(ev(x['stop']))
                require(not x['step'] and x['name'] != '_ENV' and stop-start < 66, 'unbounded inner loop')
                for i in range(start, stop+1):
                    self.tick()
                    frame = env.copy()
                    frame[x['name']] = Cell(i, False)
                    self.block(x['body'], frame)
            elif kind == 'assign':
                require(len(x['targets']) == len(x['values']) == 1, 'parallel assignment')
                dest, target = tag(x['targets'][0])
                if dest == 'name':
                    require(target in env and env[target].mutable, 'invalid assignment')
                    cell, value = env[target], ev(x['values'][0])
                    if self.effects: self.effects.assign(cell, value)
                    cell.value = value
                else:
                    require(dest == 'index', 'unsupported store')
                    t, i = ev(target['obj']), integer(ev(target['key']))-1
                    value = ev(x['values'][0])
                    require(isinstance(t, Table) and 0 <= i <= len(t.items) and i < 66, 'non-dense store')
                    if self.effects: self.effects.write(t, i, value)
                    elif i == len(t.items): t.items.append(integer(value))
                    else: t.items[i] = integer(value)
            else:
                raise ValueError('unsupported statement: '+kind)
