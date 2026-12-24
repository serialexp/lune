"""Bounded offline selection. Scores order experiments; they never prove legality."""
from dataclasses import dataclass
from math import isfinite
from typing import Callable, Iterable, Protocol
import re

MAX_CANDIDATES = 64


@dataclass(frozen=True)
class Score:
    estimate: float
    bottleneck: str

    def __post_init__(self):
        if not isfinite(self.estimate) or self.estimate <= 0 or not self.bottleneck:
            raise ValueError('invalid estimate')


@dataclass(frozen=True)
class Unsupported:
    reason: str


class Scorer(Protocol):
    version: str
    unit: str

    def __call__(self, graph: dict) -> Score | Unsupported: ...


@dataclass(frozen=True)
class Candidate:
    key: str
    code: str


@dataclass(frozen=True)
class Evaluated:
    candidate: Candidate
    score: Score | Unsupported
    binary: str
    body_bytes: int
    instructions: int


@dataclass(frozen=True)
class Selection:
    ranked: tuple[Evaluated, ...]
    unsupported: tuple[Evaluated, ...]
    shortlist: tuple[Evaluated, ...]


def evaluate(candidates: Iterable[Candidate], verify: Callable[[Candidate], dict],
             scorers: dict[str, Scorer]) -> dict[str, list[Evaluated]]:
    if not scorers:
        raise ValueError('no scorers')
    seen = set()
    results = {name: [] for name in scorers}
    for candidate in candidates:
        if len(seen) >= MAX_CANDIDATES:
            raise ValueError('candidate budget exceeded')
        if not re.fullmatch(r'[A-Za-z0-9_+-]{1,128}', candidate.key) or candidate.key in seen:
            raise ValueError('missing or duplicate identity')
        seen.add(candidate.key)
        graph = verify(candidate)
        start, stop = graph['body_range']
        ops = graph['operations']
        if not 0 <= start < stop <= len(ops) or stop-start > 40:
            raise ValueError('invalid body extent')
        size = sum(len(bytes.fromhex(op['encoding'])) for op in ops[start:stop])
        for name, scorer in scorers.items():
            result = scorer(graph)
            if not isinstance(result, (Score, Unsupported)):
                raise TypeError('invalid score result')
            results[name].append(Evaluated(candidate, result, graph['binary'], size, len(ops)))
    if not seen:
        raise ValueError('no candidates')
    return results


def select(records: Iterable[Evaluated], margin: float) -> Selection:
    if not isfinite(margin) or margin < 0:
        raise ValueError('invalid margin')
    ranked, unknown = [], []
    for record in records:
        (ranked if isinstance(record.score, Score) else unknown).append(record)
    ranked.sort(key=lambda r: (r.score.estimate, r.candidate.key))
    unknown.sort(key=lambda r: r.candidate.key)
    # Anchor to the best estimate, not to a chain of pairwise ties.
    close = tuple(r for r in ranked if r.score.estimate <= ranked[0].score.estimate+margin)
    return Selection(tuple(ranked), tuple(unknown), close)


class InstructionCount:
    version = 'count-v1'
    unit = 'instructions'

    def __call__(self, graph):
        return Score(len(graph['operations']), 'retired instructions')
