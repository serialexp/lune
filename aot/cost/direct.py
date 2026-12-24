"""Batch checked plans and decode emitted bytes, not assembly text."""
from dataclasses import dataclass, replace
from hashlib import sha256
from pathlib import Path
import struct
import subprocess
import tempfile

from dependencies import graph
from selection import MAX_CANDIDATES
import smallarray as sa


@dataclass(frozen=True)
class Image:
    data: bytes
    start: int
    end: int


def request(plan):
    widths = [w for _, w in plan.blocks]
    if (not 2 <= plan.modulus < 1 << 32 or len(widths) not in (1, 2) or plan.blocks[0][0] or
            plan.blocks[-1][0]+widths[-1] != plan.count*4 or plan.mask not in ('mem', 'reg') or
            plan.magic != ((1 << 64)+plan.modulus-1)//plan.modulus):
        raise ValueError('invalid plan handoff')
    flags = plan.rebuild | ((plan.mask == 'reg') << 1) | (plan.clean << 2)
    method = ('direct', 'divide', 'early').index(plan.reduction)
    return struct.pack('<7BI', plan.count, widths[0], widths[1] if len(widths) == 2 else 0,
                       plan.patch, plan.checksum_offset, flags, method, plan.modulus)


def compile_all(exe, plans):
    if not 1 <= len(plans) <= MAX_CANDIDATES:
        raise ValueError('invalid batch size')
    packet = b'AOT1'+bytes([len(plans)])+b''.join(map(request, plans))
    data = subprocess.check_output([exe], input=packet, timeout=30)
    pos = 0
    images = {}
    for p in plans:
        if pos+6 > len(data):
            raise ValueError('missing image')
        start, end, size = struct.unpack_from('<3H', data, pos)
        pos += 6
        code = data[pos:pos+size]
        pos += size
        constants = bytes(i^3 for i in range(16))*2 + struct.pack('<QQ', p.magic, p.modulus)
        if (start != 64 or not start < end <= size-48 or (size-48)%64 or len(code) != size or
                code[33:36] != b'\x31\xc0\xc3' or code[-48:] != constants or p.key in images):
            raise ValueError('invalid direct image')
        images[p.key] = Image(code, start, end)
    if pos != len(data):
        raise ValueError('trailing data')
    return images


def run(exe, plan, image, wire, checksum, rounds):
    if (type(rounds) is not int or not 0 < rounds < 1 << 32 or not 0 <= checksum < plan.modulus or
            len(wire) != 2+4*plan.count or wire[:2] != plan.count.to_bytes(2, 'big')):
        raise ValueError('invalid countdown entry')
    packet = b'RUN1\x01'+request(plan)+struct.pack('<IQ', rounds, checksum)+wire
    result = subprocess.check_output([exe], input=packet, timeout=60)
    if result[8:] != image.data:
        raise ValueError('executed image differs from selection')
    return struct.unpack('<Q', result[:8])[0]


def block(listing, entry):
    # The frozen witness decoder predates 4-byte lanes. VMOVD has MOV's
    # memory effects but reads/writes only four bytes of the vector register.
    pc = entry
    for line in listing.splitlines():
        fields = line.split('\t')
        if len(fields) != 3:
            continue
        address, encoding, asm = fields
        raw = bytes.fromhex(encoding)
        if int(address.strip(' :'), 16) != pc or not raw:
            raise ValueError('noncontiguous direct image')
        text = ' '.join(asm.partition('#')[0].split())
        if text.startswith('vmovd '):
            op = sa.decode(pc, raw, 'mov '+text[6:])
            def narrow(s):
                if not s.space.startswith('ymm'): return s
                if s.role == 'zero': return replace(s, start=4, size=28)
                return replace(s, size=4)
            op = replace(op, text=text, reads=tuple(map(narrow, op.reads)), writes=tuple(map(narrow, op.writes)))
        else:
            op = sa.decode(pc, raw, text)
        yield op
        if text == 'ret': return
        pc += len(raw)
    raise ValueError('unterminated direct image')


def trace(image, words=10):
    # Logical constant IDs match the calibrated graph. The actual mapping is
    # position independent. Model the same ten-op SysV caller as the witnesses.
    base = 0x488800-(len(image.data)-48)
    entry = base+image.start
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp)/'body.bin'
        path.write_bytes(image.data)
        listing = subprocess.check_output(['objdump', '-D', '-b', 'binary', '-m', 'i386:x86-64', '-Mintel', '--insn-width=16',
            f'--adjust-vma={base}', f'--start-address={entry}', f'--stop-address={base+image.end}', path], text=True)
    body = list(block(listing, entry))
    sizes = dict(sa.SIZES, wire=2+4*words, out=2+4*words, values=4*words)
    if (body[-1].pc+1 != base+image.end or
            [int(op.text.split()[1], 16) for op in body if op.text.startswith('jne ')] != [base+33]*2):
        raise ValueError('unexpected executable extent or failure branch')
    caller = [(0x4044c8, '4d89f8', 'mov r8,r15'), (0x4044cb, '89d9', 'mov ecx,ebx'),
              (0x4044cd, '4c89f2', 'mov rdx,r14'), (0x4044d0, '4c89e6', 'mov rsi,r12'),
              (0x4044d3, '4c89ef', 'mov rdi,r13'),
              (0x4044d6, 'e8'+struct.pack('<i', entry-0x4044db).hex(), f'call {entry:x}'),
              (0x4044db, '83f801', 'cmp eax,0x1'), (0x4044de, '0f85e4020000', 'jne 4047c8'),
              (0x4044e4, '83eb01', 'sub ebx,0x1'), (0x4044e7, '75df', 'jne 4044c8')]
    boundary = [sa.decode(pc, bytes.fromhex(raw), text) for pc, raw, text in caller]
    return dict(binary=sha256(image.data).hexdigest(), body_range=[6, 6+len(body)],
                **graph(boundary[:6]+body+boundary[6:], sizes))


def compare(actual, witness):
    # Only CALL and constant-pool displacements may differ; compare resolved targets.
    def normalized(g):
        start, stop = g['body_range']
        if start != 6 or len(g['operations']) != stop+4:
            raise ValueError('unexpected caller extent')
        for i, op in enumerate(g['operations']):
            raw = bytes.fromhex(op['encoding'])
            if i == start-1:
                # Relocated CALL must still target this image's first instruction.
                target = g['operations'][start]['pc']
                if raw != b'\xe8'+struct.pack('<i', target-op['pc']-5):
                    raise ValueError('unexpected caller target')
                raw = raw[:1]
            constants = [s['start'] for s in op['reads'] if s['space'] == 'constants']
            yield (raw[:-4] if constants else raw), constants
    if (list(normalized(actual)) != list(normalized(witness)) or actual['edges'] != witness['edges'] or
            actual['invariants'] != witness['invariants']):
        raise ValueError('direct encoding differs from witness')
