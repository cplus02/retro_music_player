#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Pack only reviewed gaps. Original and same-family melodic presets stay native."""
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
out = Path(__file__).resolve().parents[1] / 'Sources/MidiBackends/FluidSynth/GeneralUser.json'
mel = json.loads((root / 'iterate-mel/recipes.json').read_text())
drums = json.loads((root / 'iterate-drums/recipes.json').read_text())
records = []

# No suitable GU instrument family. Adding a new search result is opt-in.
gaps = {('gs', 10, 125), ('gs', 11, 124),  # Calculating, MC-500 Beep
        *(('xg', 64, pc) for pc in (53, 54, 55, 57, 90, 91, 93))}


def add(standard, msb, pc, name, rows):
    assert all(len(r) == 26 for r in rows)
    values = [float(format(v, '.9g')) if v % 1 else int(v) for r in rows for v in r]
    records.append(json.dumps(dict(standard=standard, msb=msb, pc=pc, name=name,
                                   values=values), ensure_ascii=False, allow_nan=False, separators=(',', ':')))


for m in mel:
    standard = 'xg' if m['source'].startswith('xg') else m['source']
    address = standard, m['msb'], m['pc']
    if address not in gaps:
        continue
    gaps.remove(address)
    final = m['allNotes']['final']
    row = []
    for preset, gain in zip(final['pair'], final['linear']):
        bank, pc = map(int, preset.split(':'))
        row.extend([bank, pc, -1, gain, 0, 0])
    add(*address, m['name'], [row + final['fx']])
assert not gaps

# XG SFX kits mix mapped keys from GU's SFX kit and standalone melodic
# presets. One native layer at unity, no envelopes/filters for either kind.
kits = [
    {36: 48, 37: 49, 38: 49, 39: 50, 40: 48, 41: 49, 52: 51, 68: 79,
     69: 80, 70: 81, 71: 83, 72: 84, 73: 82, 74: 81, 84: 76, 85: 77,
     86: 78, 87: 78, 88: 76},
    {37: 59, 38: 60, 39: 61, 40: 61, 41: 62, 43: 61, 44: 61, 52: 63,
     53: 64, 54: 65, 55: 66, 56: 67, 57: 68, 58: 69, 59: 71, 61: 68,
     68: 52, 69: 53, 70: 54, 71: 55, 72: 56, 73: 58, 84: 73, 85: 74,
     86: 75, 87: 75, 88: 75},
]
voices = {(1, 36): (1, 124), (1, 42): (1, 124), (1, 60): (9, 125), (1, 64): (11, 96)}
missing = {(0, 28), (0, 29), (0, 89), (0, 90), (0, 91), (1, 62), (1, 63), (1, 65)}
for program, kit in enumerate(kits):
    rows = []
    for d in drums:
        bank, pc, key = d['rom']
        if (bank, pc) != (126, program):
            continue
        assert key == len(rows)
        if key in kit:
            row = [128, 56, kit[key], 1] + [0] * 22
        elif (pc, key) in voices:
            row = [*voices[pc, key], 60, 1] + [0] * 22
        elif (pc, key) in missing:
            row = []
            for layer in d['layers']:
                row.extend([*layer['gu'], layer['gain'] * d['trim'], layer['cents'], layer['shift_frames']])
            row += [0] * (12 - len(row)) + d['envelope_db'] + [0, 0]
        else:
            assert not d['layers'], (pc, key)
            row = [0] * 26
        rows.append(row)
    assert len(rows) == 128
    add('xg', 126, program, f'SFX Kit {program + 1}', rows)

out.write_text('[\n' + ',\n'.join(records) + '\n]\n')
