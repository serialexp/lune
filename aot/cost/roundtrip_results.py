"""Compare frozen whole-loop proxies with all directly paired public replicas."""
import argparse
from collections import Counter, defaultdict
from hashlib import sha256
import json
from pathlib import Path
from statistics import median

import measured
import reader_results
import roundtrip as rt
import roundtrip_model as model

SUMMARY = 'ec248713a898112956e1b6d6cb5858f12d44d2492e7986995270e42b0f940f8a'


def decision(a, b, margin):
    if abs(a-b) <= margin:
        return 'unresolved'
    return 'A' if a < b else 'B'


def score(frozen, samples):
    predictions = frozen['predictions']
    copies = defaultdict(list)
    methods = list(next(iter(predictions.values()))['estimates'])
    counts = {key: Counter() for key in ['count', *methods]}
    comparisons = []
    for (a, b), pairs in zip(frozen['pairs'], samples, strict=True):
        obs = reader_results.compare(pairs)
        copies[a].append(obs['a'])
        copies[b].append(obs['b'])
        x, y = predictions[a], predictions[b]
        choices = {'count': decision(x['features']['instructions'], y['features']['instructions'], 0)}
        for key in methods:
            choices[key] = decision(x['estimates'][key], y['estimates'][key], frozen['margin'])
        for key, choice in choices.items():
            if obs['faster'] == 'tie':
                outcome = 'tie_abstain' if choice == 'unresolved' else 'tie_called'
            elif choice == 'unresolved':
                outcome = 'abstain'
            else:
                outcome = 'correct' if choice == obs['faster'] else 'wrong'
            counts[key][outcome] += 1
        comparisons.append(dict(first=a, second=b, predictions=choices, **obs))
    results = {}
    for name, row in predictions.items():
        values = copies[name]
        observed = median(values)
        errors = {key: value/observed-1 for key, value in row['estimates'].items()}
        results[name] = dict(**row, observed=observed, range=[min(values), max(values)], relative_error=errors)
    errors = {key: median(abs(r['relative_error'][key]) for r in results.values()) for key in methods}
    by_body = defaultdict(list)
    for r in results.values():
        by_body[r['features']['body']].append(r)
    # The ten 26-op variants dominate the pooled median. Also give each
    # instruction-count stratum equal visibility, without refitting.
    strata = {n: {key: median(abs(r['relative_error'][key]) for r in rows) for key in methods}
              for n, rows in by_body.items()}
    return dict(candidates=results, decisions=counts, median_ape=errors,
                body_median_ape=strata, comparisons=comparisons)


def report(root):
    frozen = model.freeze(root)
    if sha256(model.encode(frozen)).hexdigest() != model.FROZEN:
        raise ValueError('prediction drift')
    samples = reader_results.replay_image(root/'isolated-roundtrip-v1', rt, SUMMARY, frozen['environment'])
    return dict(schema=rt.NAME, frozen=model.FROZEN, summary=SUMMARY, scope=frozen['scope'],
                unsupported=frozen['unsupported'], margin=frozen['margin'], seed=measured.SEED,
                draws=measured.DRAWS, units='core cycles per round trip', **score(frozen, samples))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    result = report(args.root)
    with args.output.open('xb') as out:
        out.write(model.encode(result))
    for name, r in result['candidates'].items():
        print(f"{name:28} {r['estimates']['combined']:6.3f} / {r['observed']:6.3f} {r['relative_error']['combined']:+.2%}")
    print(result['median_ape'])
    for key, counts in result['decisions'].items():
        print(key, dict(counts))
