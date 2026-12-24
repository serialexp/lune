"""Score pre-acquisition path sums, counting each unique path/placement once."""
import argparse
from collections import Counter, defaultdict
import json
from pathlib import Path
from statistics import median

import composition as cp
import evidence
import measured
import reader_results


def score(rows):
    outcomes = defaultdict(Counter)
    per_mode = defaultdict(list)
    observations = defaultdict(list)
    for row in rows:
        first, second = (cp.Case(offset=0, **row[k]) for k in ('first', 'second'))
        a, b = cp.predict(first), cp.predict(second)
        expected = measured.ordering(a/b, a/b)
        row.update(prediction=[a, b], expected=expected)
        for p in row['placements']:
            mode = 'branch' if first.branch else 'nop'
            outcomes[mode+'-'+row['contrast']][p['faster']] += 1
            for case, side in ((first, 'a'), (second, 'b')):
                observations[case, p['offset']].append(p[side])
    paths = defaultdict(list)
    errors = []
    for (case, offset), values in observations.items():
        actual = median(values)
        prediction = cp.predict(case)
        paths[case].append(dict(offset=offset, cycles=actual, residual=actual-prediction, arms=len(values)))
        error = abs(actual-prediction)/actual
        errors.append(error)
        per_mode['branch' if case.branch else 'nop'].append(error)
    return dict(outcomes=dict(outcomes), unique_placements=len(errors), median_ape=median(errors), max_ape=max(errors),
                by_mode={k: dict(median_ape=median(v), max_ape=max(v)) for k, v in per_mode.items()},
                paths=[dict(chain=c.chain, branch=c.branch, prediction=cp.predict(c),
                            cycles=median(p['cycles'] for p in points), placements=points)
                       for c, points in paths.items()])


def build(root):
    evidence.checked(root/'vector-depth-v1.json', cp.PARENT)
    samples = reader_results.replay(root/'isolated-composition-v1', cp)
    result = reader_results.report(samples, cp)
    result.update(parent=cp.PARENT, audit=score(result['rows']))
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    result = build(args.root)
    with args.output.open('x') as f:
        json.dump(result, f, sort_keys=True, indent=2, allow_nan=False)
        f.write('\n')
    print({k: v for k, v in result['audit'].items() if k != 'paths'})
    for row in result['rows']:
        a, b = row['first'], row['second']
        print(row['contrast'], 'JE' if a['branch'] else 'NOP', a['chain'], b['chain'],
              row['prediction'], f"{row['a']:.3f} / {row['b']:.3f}",
              ' '.join(p['faster'] for p in row['placements']))
