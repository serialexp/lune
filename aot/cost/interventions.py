"""Repeat the translation and a one-operation contrast under matched interventions."""
import sys

import crossed
from crossed import body, inspect, reference
import vector_image

NAME = 'interventions-v1'
ASSEMBLY = 'interventions.S'
SOURCES = ('interventions.py', *crossed.SOURCES)


def contrasts():
    for mode in crossed.MODES:
        yield 'translate', crossed.EARLY, crossed.LATE, mode
        yield 'move-mul', (5, 14), crossed.LATE, mode


def pairs():
    yield from crossed.matched(contrasts())


def cases():
    yield from crossed.flatten(pairs())


def build(root):
    return vector_image.build(root, sys.modules[__name__])


if __name__ == '__main__':
    vector_image.main(sys.modules[__name__])
