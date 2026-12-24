"""Freeze public whole-loop transfer hypotheses before measuring any replicas."""
import argparse
from hashlib import sha256
import json
from pathlib import Path

import evidence
import mixed
import reader_results
import roundtrip as rt

FROZEN = '6879acc53bf4c6743dcdbcd6841c669bebc73bb4db04ed0b7d27aafd2288d199'


def reduction(g):
    # The synthesis interleaves independent comparisons with the reduction
    # and chooses the other result register. Check the actual carried slice.
    carry, = [e for e in g['edges'] if e['space'] == 'checksum']
    ops = g['operations']
    if ops[carry['producer']]['text'] == 'mov QWORD PTR [r8],rdx':
        return mixed.recurrence(g)
    parents = [set() for _ in ops]
    for e in g['edges']:
        if not e['distance']:
            parents[e['consumer']].add(e['producer'])
    start, end = carry['consumer'], carry['producer']
    if (carry['distance'], carry['size'], carry['start']) != (1, 8, 0) or start >= end:
        raise ValueError('unsupported carry')
    forward, backward = {start}, {end}
    for i in range(start+1, end+1):
        if parents[i] & forward:
            forward.add(i)
    for i in range(end, start, -1):
        if i in backward:
            backward.update(parents[i])
    ids = sorted(forward & backward)
    if [ops[i]['text'] for i in ids] != ['add rdx,QWORD PTR [r8]', 'mov rax,rdx',
            'sub rax,0x3b9aca07', 'cmovb rax,rdx', 'mov QWORD PTR [r8],rax']:
        raise ValueError('unmatched conditional path')
    return 'conditional', ids


def features(g):
    kind, ids = reduction(g)
    ops = g['operations']
    wire = [e for e in g['edges'] if e['space'] == 'wire']
    width = 8
    if wire:
        vector, scalar = wire
        width = ops[vector['consumer']]['reads'][vector['input']]['size']
        if (width not in (8, 16, 32) or vector['producer'] != scalar['producer'] or
                any((e['distance'], e['start'], e['size']) != (0, 2, 1) for e in wire) or
                ops[scalar['consumer']]['text'] != 'movbe eax,DWORD PTR [rdi+0x2]'):
            raise ValueError('unsupported overlap')
        # Require a real path from the wider overlapping load to a branch,
        # not merely two overlapping reads somewhere in the same function.
        live = {vector['consumer']}
        for e in g['edges']:
            if not e['distance'] and e['producer'] in live:
                live.add(e['consumer'])
        if not any(e['space'] == 'zf' and e['producer'] in live and not e['distance'] and
                   ops[e['producer']]['text'].startswith('vptest ') and
                   ops[e['consumer']]['text'].startswith('jne ') for e in g['edges']):
            raise ValueError('unmatched packed consumer')
    start, stop = g['body_range']
    return dict(body=stop-start, instructions=len(ops), width=width, overlaps=len(wire),
                reduction=kind, carried=ids, binary=g['binary'])


def freeze(root):
    constraints = json.loads(evidence.checked(root/'ryzen-constraints-v1.json', mixed.CONSTRAINTS))
    public = json.loads(evidence.checked(root/'ryzen-measured-v1.json', constraints['measured_sha256']))
    null = public['null_a']
    # A delivery proxy, not an architectural dispatch width or a lower bound.
    peak = max(a['instructions']/a['cycles_per_trip'] for r in public['contexts'] for a in r['arms'])
    packed = {}
    directory = root/'isolated-readers-v1'
    samples = reader_results.replay(directory)
    if json.loads((directory/'manifest.json').read_text())['environment'] != public['environment']:
        raise ValueError('incompatible reader host')
    for row in reader_results.report(samples)['rows']:
        c = row['first']
        if row['contrast'] == 'overlap' and c['work'] == 'shuffle' and c['late'] and c['delay'] == 'none':
            packed[c['width']] = row['a'], row['b']
    paths = mixed.build(root)['observations']
    predictions = {}
    for name, graph in rt.graphs(root).items():
        f = features(graph)
        n, overlap = f['instructions'], f['overlaps']
        delivery = n/peak
        carry = paths[f['reduction']]['linked']['center']
        reader = packed[f['width']][0 if overlap else 1]
        estimates = dict(null_a=n*null['instruction']+overlap*null['overlap'],
                         carry_delivery=max(delivery, carry), packed_delivery=max(delivery, reader),
                         combined=max(delivery, carry, reader))
        predictions[name] = dict(features=f, delivery=delivery, carry=carry, reader=reader, estimates=estimates)
    return dict(schema='roundtrip-transfer-v1', scope='known diagnostic proxies only',
                scenario=public['scenario'], environment=public['environment'], peak_ipc=peak,
                sources=[mixed.CONSTRAINTS, mixed.SUMMARY, reader_results.SUMMARY],
                predictions=predictions, unsupported=sorted(set(json.loads((rt.HERE/'corpus.json').read_text())
                    ['candidates'])-set(predictions)), pairs=list(rt.pairs()), margin=1)


def encode(model):
    return (json.dumps(model, sort_keys=True, indent=2, allow_nan=False)+'\n').encode()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    model = freeze(args.root)
    data = encode(model)
    with args.output.open('xb') as stream:
        stream.write(data)
    print(sha256(data).hexdigest())
    for name, row in model['predictions'].items():
        print(name, row['features']['body'], row['estimates']['combined'])
