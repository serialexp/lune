"""Profile-backed scorer and the packed graph adapter. No final candidate timings."""
from dataclasses import dataclass
from hashlib import sha256
import json
from pathlib import Path
from typing import Callable

import evidence
import mixed
import reader_results
import roundtrip_model
from selection import Score, Unsupported


@dataclass(frozen=True)
class Paths:
    recurrence: str
    consumer: tuple[int, bool]


@dataclass(frozen=True)
class Profile:
    ipc: float
    recurrences: dict[str, float]
    consumers: dict[tuple[int, bool], float]
    source: str


def ryzen(root: Path) -> Profile:
    constraints = json.loads(evidence.checked(root/'ryzen-constraints-v1.json', mixed.CONSTRAINTS))
    public = json.loads(evidence.checked(root/'ryzen-measured-v1.json', constraints['measured_sha256']))
    peak = max(a['instructions']/a['cycles_per_trip'] for r in public['contexts'] for a in r['arms'])
    directory = root/'isolated-readers-v1'
    samples = reader_results.replay_image(directory, reader_results.readers, reader_results.SUMMARY,
                                         public['environment'])
    packed = {}
    for row in reader_results.report(samples)['rows']:
        c = row['first']
        if row['contrast'] == 'overlap' and c['work'] == 'shuffle' and c['late'] and c['delay'] == 'none':
            for overlap, arm in ((True, 'a'), (False, 'b')):
                packed[c['width'], overlap] = row[arm]
    manifest, samples = mixed.replay(root/'isolated-mixed-v1')
    if manifest['environment'] != public['environment']:
        raise ValueError('incompatible calibration host')
    carry = {k: v['linked']['center'] for k, v in mixed.observations(samples).items()
             if k in mixed.mp.CHAINS}
    source = sha256((mixed.CONSTRAINTS+mixed.SUMMARY+reader_results.SUMMARY).encode()).hexdigest()
    return Profile(peak, carry, packed, source)


def packed_extractor(program):
    # Only the profile knows which contracts were calibrated. Unsupported
    # layouts remain eligible for emission and other scorers.
    add = program.operations[-1]
    if (program.words, program.operations[0].offset, add.slot, add.modulus) == (10, 2, 0, 1000000007):
        return packed_paths
    return lambda graph: Unsupported('outside calibrated packed contract')


def packed_paths(graph):
    """Only for the verified two-block grammar, not arbitrary x86."""
    f = roundtrip_model.features(graph)
    return Paths(f['reduction'], (f['width'], bool(f['overlaps'])))


@dataclass(frozen=True)
class DependencyScore:
    profile: Profile
    extract: Callable[[dict], Paths | Unsupported]
    version = 'path-max-v1'
    unit = 'cycles per trip'

    def __call__(self, graph):
        paths = self.extract(graph)
        if isinstance(paths, Unsupported):
            return paths
        p = self.profile
        if paths.recurrence not in p.recurrences or paths.consumer not in p.consumers:
            return Unsupported('missing calibrated path')
        costs = {'delivery': len(graph['operations'])/p.ipc,
                 'recurrence': p.recurrences[paths.recurrence],
                 'consumer': p.consumers[paths.consumer]}
        limiting = max(costs, key=costs.get)
        return Score(costs[limiting], limiting)
