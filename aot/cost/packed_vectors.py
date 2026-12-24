"""Vector instructions with virtual values; no-spill allocation across XMM/YMM aliases."""
from dataclasses import dataclass

from packed_lower import Plan


@dataclass(frozen=True)
class Instruction:
    opcode: str
    width: int
    sources: tuple[str, ...]
    dest: str | None = None
    reuse: str | None = None


def select(plan: Plan):
    # @ names are values; other operands are fixed memory / ABI operands.
    mask = '@mask' if plan.mask == 'reg' else '.Lswap(%rip)'
    if plan.mask == 'reg':
        yield Instruction('vmovdqa', 32, ('.Lswap(%rip)',), mask)
    total = None
    for i, (offset, width) in enumerate(plan.blocks):
        move = {4: 'vmovd', 8: 'vmovq', 16: 'vmovdqu', 32: 'vmovdqu'}[width]
        src, native, encoded, delta = (f'@{role}{i}' for role in ('src', 'native', 'encoded', 'delta'))
        source = '%rax' if not i and plan.rebuild else f'{offset+2}(%rdi)'
        yield Instruction(move, width, (source,), src)
        yield Instruction('vpshufb', width, (mask, src), native)
        yield Instruction(move, width, (native, f'{offset}(%rsi)'))
        yield Instruction('vpshufb', width, (mask, native), encoded, native)
        yield Instruction(move, width, (encoded, f'{offset+2}(%rdx)'))
        yield Instruction('vpxor', width, (src, encoded), delta, encoded if i else None)
        if total is not None:
            # VEX narrow definitions clear unused lanes before the wide OR.
            yield Instruction('vpor', 32, (delta, total), f'@total{i}', total)
            total = f'@total{i}'
        else:
            total = delta
    if total is None:
        raise ValueError('missing comparison')
    yield Instruction('vptest', 32, (total, total))


def allocate(ops, registers=16):
    """Last uses release the entire physical register. Prefer dying tied inputs."""
    if not 1 <= registers <= 16:
        raise ValueError('invalid register budget')
    ops = tuple(ops)
    last = {src: i for i, op in enumerate(ops) for src in op.sources if src.startswith('@')}
    live, defined = {}, set()
    for i, op in enumerate(ops):
        prefix = '%ymm' if op.width == 32 else '%xmm'
        if any(s.startswith('@') and s not in live for s in op.sources):
            raise ValueError('undefined vector input')
        args = [prefix+str(live[s]) if s.startswith('@') else s for s in op.sources]
        if op.dest is not None:
            if op.dest in defined or last.get(op.dest, -1) <= i:
                raise ValueError('invalid vector definition')
            defined.add(op.dest)
            free = [r for r in range(registers) if r not in live.values()]
            dying = [live[s] for s in op.sources if last.get(s) == i]
            # Reserve low IDs for short-lived temporaries. Prefer a distinct
            # accumulator so the next block can reuse the same scratch pair.
            preferred = 3 if op.dest == '@mask' else None
            if op.reuse in op.sources and last.get(op.reuse) == i:
                reg = live[op.reuse]
            elif preferred in free:
                reg = preferred
            elif free or dying:
                reg = (free or dying)[0]
            else:
                raise ValueError('vector spill required')
            live[op.dest] = reg
            args.append(prefix+str(reg))
        for src in op.sources:
            if last.get(src) == i:
                live.pop(src, None)
        yield op.opcode + ' ' + ', '.join(args)
