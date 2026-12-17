"""Compare one complete DK4 trace against MUSIC.BIN v0.38."""

import csv
import sys
import gzip
from pathlib import Path
from collections import Counter, defaultdict
import numpy as np

base = Path(__file__).parent
with open(base / "tracks.csv") as f:
    end = {r[0]: list(map(int, r[4:])) for r in list(csv.reader(f))[1:]}


def duration(k):
    return 101248 if k == "M27.M" else max(end[k])


ref = base / "registers.csv.gz"
tempo = defaultdict(dict)
driver = defaultdict(dict)
seen = set()


def stream(file):
    last = None
    x = None
    for line in gzip.open(file, "rt") if file == ref else open(file):
        if line.startswith("tempo "):
            _, k, t, v = line.split()
            tempo[k][int(t)] = int(v)
            continue
        if line.startswith("song,"):
            continue
        if line.startswith("song "):
            a = line.split()
            if list(map(int, a[2:])) != [duration(a[1])] + end[a[1]] + [0]:
                sys.exit(f"Unexpected length or unknown commands: {a}")
            continue
        k, t, r, v = line.replace(",", " ").split()
        if last != k:
            keys = [0] * 3
            if last:
                yield last, x
            last = k
            n = duration(k)
            x = np.full((n, 188), -1, dtype="i")
            x[0] = 0
            x[0, 7] = 56 if file == ref else 63
        t, r, v = int(t), int(r, 0), int(v, 0)
        if t >= n:
            continue
        t = max(0, t)
        if r == 38 and file == ref:
            driver[k][t] = round((256 - v) * 1152 * 48000000 / 3993600)
        if r == 40:
            if v & 7 > 2:
                continue
            r = 180 + 4 + (v & 3)
            v >>= 4
            if v and not keys[r - 184]:
                x[t, 11 + r - 184] = 1
            keys[r - 184] = v
        x[t, r] = v
    if last is not None:
        yield last, x


def state(x):
    y = x.copy()
    for r in range(188):
        if r in (11, 12, 13):
            y[:, r] = x[:, r] > 0
        else:
            y[:, r] = x[
                np.maximum.accumulate(np.where(x[:, r] >= 0, np.arange(len(x)), 0)), r
            ]
    return y


out = csv.writer(sys.stdout)
ex = csv.writer(sys.stderr)
ex.writerow(["song", "part", "group", "tick", "driver", "swift"])
tot = Counter()
songs = defaultdict(set)
for (k, x), (j, y) in zip(stream(ref), stream(sys.argv[1]), strict=True):
    if k != j or k in seen:
        sys.exit(f"Unexpected song order: {k}, {j}")
    seen.add(k)
    a, b = state(x), state(y)
    for i in range(3):
        on = (a[:, 184 + i] | b[:, 184 + i]) != 0
        amp = (a[:, 8 + i] | b[:, 8 + i]) != 0

        def check(label, p, q, mask=True):
            z = np.flatnonzero((p != q) & mask)
            counts[label] = len(z)
            if len(z):
                songs[label].add(k)
                tot[label] += len(z)
                t = z[0]
                ex.writerow([k, i + 1, label, t, p[t], q[t]])

        counts = {}
        check("FMtrigger", a[:, 11 + i], b[:, 11 + i])
        check("FMpan", a[:, 180 + i] & 192, b[:, 180 + i] & 192, on)
        check("FMgate", a[:, 184 + i], b[:, 184 + i])

        def freq(s):
            return s[:, 160 + i] + 256 * (s[:, 164 + i] & 63)

        check("FMpitch", freq(a), freq(b), on)
        for name, regs in [
            ("FMTL", range(64, 80, 4)),
            ("FMvoice", [176] + [r for r in range(48, 144, 4) if not 64 <= r < 80]),
        ]:
            regs = np.array(regs) + i
            check(
                name,
                (a[:, regs] != b[:, regs]).any(axis=1).astype(int),
                np.zeros(len(a), int),
                on,
            )
        check("SSGamp", a[:, 8 + i], b[:, 8 + i])

        def period(s):
            return s[:, 2 * i] + 256 * (s[:, 2 * i + 1] & 15)

        check(
            "SSGperiod",
            period(a),
            period(b),
            amp & (((a[:, 7] & b[:, 7]) >> i & 1) == 0),
        )
        check("SSGmix", (a[:, 7] >> i) & 9, (b[:, 7] >> i) & 9, amp)
        check(
            "SSGnoise",
            a[:, 6],
            b[:, 6],
            amp & (((a[:, 7] & b[:, 7]) >> (i + 3) & 1) == 0),
        )
        if i == 0 and k == list(end)[0]:
            out.writerow(["song", "part", "ticks", *counts])
        out.writerow([k, i + 1, len(a), *counts.values()])

if seen != set(end):
    sys.exit("Incomplete corpus")
for k in end:
    if driver[k] != tempo[k]:
        sys.exit(f"Timer mismatch {k}: {driver[k]} vs {tempo[k]}")
if tot:
    sys.exit(str(dict(tot)))
print("All songs match", len(seen), file=sys.stderr)
