"""Compare fixed-work depth curves with independent serialized register costs."""
import argparse
import json
from pathlib import Path

import reader_results
import vector_depth as vd


def analyze(rows):
    curves = {}
    for op in vd.OPS:
        selected = [r for r in rows if r['first']['op'] == op]
        serial, = [r for r in selected if r['contrast'] == 'serial']
        source, = [r for r in selected if r['contrast'] == 'source']
        points = [r for r in selected if r['contrast'] == 'branch']
        depths = [r['first']['depth'] for r in points]
        if tuple(depths) != vd.depth.DEPTHS or len(selected) != len(depths)+2:
            raise ValueError('incomplete vector sweep')
        lag = serial['b']/32
        curve = dict(serial16=serial['a']/16, serial32=lag, depths=depths,
                     loaded16=source['a'], independent16=source['b'])
        for key, name in [('a', 'branch'), ('b', 'nop')]:
            values = [r[key] for r in points]
            slope = (values[-1]-values[0])/depths[-1]
            curve[name] = dict(cycles=values, endpoint_slope=slope, slope_over_lag=slope/lag,
                               max_line_error=max(abs(y-values[0]-d*slope) for d, y in zip(depths, values)))
        curve['branch_deltas'] = [r['a']-r['b'] for r in points]
        curves[op] = curve
    return curves


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    result = reader_results.report(reader_results.replay(args.root, vd), vd)
    result['curves'] = analyze(result['rows'])
    with args.output.open('x') as f:
        json.dump(result, f, sort_keys=True, indent=2, allow_nan=False)
        f.write('\n')
    for op, row in result['curves'].items():
        print(op, 'serialized', row['serial16'], row['serial32'], 'independent', row['independent16'])
        for name in ('branch', 'nop'):
            print(name, row[name])
