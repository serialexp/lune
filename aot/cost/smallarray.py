"""Success-path operand contracts for the pinned bounds-v1 round trips only."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import re

from dependencies import Operation, Slice, graph

REGIONS = {'rdi': 'wire', 'rsi': 'values', 'rdx': 'out', 'r8': 'checksum'}
GPRS = 'rax rbx rcx rdx rdi rsi rsp r8 r12 r13 r14 r15'.split()
VECTORS = [f'ymm{i}' for i in range(16)]
SIZES = dict(wire=42, values=40, out=42, checksum=8, stack=8, constants=1 << 32,
             cf=1, zf=1, **dict.fromkeys(GPRS, 8), **dict.fromkeys(VECTORS, 32))
WIDTH = dict(BYTE=1, WORD=2, DWORD=4, QWORD=8, XMMWORD=16, YMMWORD=32)
MEM = re.compile(r'(\w+) PTR \[(\w+)(?:\+(0x[0-9a-f]+))?\]')


def register(name):
    if name in GPRS or name in VECTORS:
        return name, SIZES[name]
    if name in ('al', 'cl'):
        return 'r'+name[0]+'x', 1
    if name in ('eax', 'ebx', 'ecx', 'edx'):
        return 'r'+name[1:], 4
    if name.startswith('xmm') and 'y'+name[1:] in VECTORS:
        return 'y'+name[1:], 16
    raise ValueError(f'unknown register: {name}')


def decode(pc, raw, text):
    op, _, operands = text.partition(' ')
    args = operands.split(',') if operands else []
    reads, writes = [], []

    def access(arg, role, write=False):
        parts = writes if write else reads
        if match := MEM.fullmatch(arg):
            width, base, displacement = match.groups()
            offset = int(displacement or '0', 16)
            if base == 'rip' and not write:
                region = 'constants'
                offset += pc + len(raw)
            else:
                region = REGIONS[base]
                reads.append(Slice(base, 0, 8, 'address'))
            parts.append(Slice(region, offset, WIDTH[width], role))
        elif not write and re.fullmatch('0x[0-9a-f]+', arg):
            return
        else:
            name, width = register(arg)
            if op == 'vmovq':
                width = 8
            parts.append(Slice(name, 0, width, role))
            if write and width != 1 and width < SIZES[name]:
                writes.append(Slice(name, width, SIZES[name]-width, 'zero'))

    if op in ('call', 'ret'):
        reads.append(Slice('rsp', 0, 8, 'address'))
        writes.append(Slice('rsp', 0, 8, 'stack-pointer'))
        (writes if op == 'call' else reads).append(Slice('stack', 0, 8, 'return-address'))
    elif op == 'jne':
        reads.append(Slice('zf', 0, 1, 'condition'))
    elif op == 'vzeroupper':
        writes.extend(Slice(name, 16, 16, 'zero') for name in VECTORS)
    elif op in ('div', 'mul'):
        access('rax', 'implicit')
        if op == 'div':
            access('rdx', 'implicit')
        access(args[0], 'source')
        access('rax', 'low' if op == 'mul' else 'quotient', True)
        access('rdx', 'high' if op == 'mul' else 'remainder', True)
    elif op in ('cmp', 'vptest'):
        for arg in args:
            access(arg, 'source')
    elif op == 'xor' and args == ['edx', 'edx']:
        access('edx', 'zero', True)
    elif op in ('mov', 'movbe', 'vmovq', 'vmovdqu', 'vmovdqa', 'vpshufb', 'vpxor', 'vpor',
                'add', 'imul', 'sub', 'shl', 'bswap', 'cmovb'):
        if op == 'cmovb':
            reads.append(Slice('cf', 0, 1, 'condition'))
        if op in ('add', 'imul', 'sub', 'shl', 'bswap', 'cmovb'):
            access(args[0], 'tied')
        for arg in args[1:]:
            access(arg, 'source')
        access(args[0], 'result', True)
    else:
        raise ValueError(f'unsupported instruction: {text}')
    if op in ('cmp', 'vptest', 'sub', 'shl', 'add', 'xor', 'imul', 'mul', 'div'):
        for flag in ('cf', 'zf'):
            undefined = op == 'div' or (flag == 'zf' and op in ('imul', 'mul'))
            writes.append(Slice(flag, 0, 1, 'undefined' if undefined else 'flags'))
    return Operation(pc, raw.hex(), text, tuple(reads), tuple(writes))


def block(listing, start, stop):
    lines = listing.splitlines()
    index = next(i for i, line in enumerate(lines) if line.strip().startswith(f'{start:x}:'))
    pc = start
    while index < len(lines):
        addr, data, asm = lines[index].split('\t')
        if int(addr.strip(' :'), 16) != pc:
            raise ValueError('noncontiguous block')
        raw = bytes.fromhex(data)
        index += 1
        while index < len(lines) and lines[index].count('\t') == 1:
            addr, data = lines[index].split('\t')
            if int(addr.strip(' :'), 16) != pc + len(raw):
                raise ValueError('broken instruction continuation')
            raw += bytes.fromhex(data)
            index += 1
        text = ' '.join(asm.partition('#')[0].split())
        yield decode(pc, raw, text)
        if text.split()[0] == stop:
            return
        pc += len(raw)
    raise ValueError('unterminated block')


def trace(path, record):
    data = path.read_bytes()
    if sha256(data).hexdigest() != record['disassembly']:
        raise ValueError(f'linked listing drift: {path}')
    listing = data.decode()
    # Identical GCC timed loop in all 15 pinned images, not the earlier
    # correctness call. Both JNE failures in the body fall through here.
    prefix = list(block(listing, 0x4044c8, 'call'))
    body = list(block(listing, record['addresses']['round_trip'], 'ret'))
    suffix = list(block(listing, 0x4044db, 'sub')) + list(block(listing, 0x4044e7, 'jne'))
    if (prefix[-1].text != f"call {body[0].pc:x} <round_trip>" or
            not suffix[-1].text.startswith('jne 4044c8 ') or len(prefix) != 6 or len(suffix) != 4):
        raise ValueError('unexpected timed caller')
    result = graph(prefix + body + suffix, SIZES)
    return dict(binary=record['binary'], disassembly=record['disassembly'],
                body_range=[len(prefix), len(prefix)+len(body)], **result)


def report(root):
    records = json.loads(Path(__file__).with_name('corpus.json').read_text())['candidates']
    traces = {name: trace(root/name/'linked.txt', row) for name, row in records.items()
              if name.startswith('bounds-v1/')}
    if len(traces) != 15:
        raise ValueError('unexpected bounds corpus')
    return dict(version=1, contract='smallarray-round-trip-success-steady-state', traces=traces)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    result = report(args.root)
    with args.output.open('x') as f:
        json.dump(result, f, sort_keys=True, separators=(',', ':'))
        f.write('\n')
    print(len(result['traces']), 'fixed traces (unpriced)')
