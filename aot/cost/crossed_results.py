"""Orient reverse-arm copies for description, retaining original paired decisions."""
from collections import defaultdict
from statistics import median


def summarize(rows):
    cells = defaultdict(list)
    contrasts = []
    for ab, ba in zip(rows[::2], rows[1::2], strict=True):
        if (ab['contrast'] != ba['contrast'] or ab['first'] != ba['second'] or
                ab['second'] != ba['first'] or ab['first']['mode'] != ab['second']['mode']):
            raise ValueError('unmatched reverse arms')
        mode = ab['first']['mode']
        deltas = []
        decisions = {'first': 0, 'second': 0, 'tie': 0}
        for row, sign in ((ab, 1), (ba, -1)):
            for p in row['placements']:
                for key, arm in (('first', 'a'), ('second', 'b')):
                    cells[mode, tuple(row[key]['slots'])].append(p[arm])
                deltas.append(sign*(p['b']-p['a']))
                winner = p['faster']
                if winner == 'tie':
                    decisions['tie'] += 1
                else:
                    decisions['first' if (winner == 'A') == (sign == 1) else 'second'] += 1
        contrasts.append(dict(mode=mode, contrast=ab['contrast'], first=ab['first']['slots'],
                              second=ab['second']['slots'], decisions=decisions,
                              second_minus_first=[min(deltas), max(deltas)]))
    return dict(contrasts=contrasts, cells=[dict(mode=mode, slots=slots, copies=len(values),
                                                median=median(values))
                                           for (mode, slots), values in sorted(cells.items())])
