#!/usr/bin/env python3
# Batch-6 B: realtime loop-playback memory sampler.
# Spawns release `midi-cli play --loop-count N` (AVAudioEngine realtime
# path), samples RSS every 10 s, watches the 1 Hz status line for stalls
# (>10 s without a line = hang finding) and loop wraps (position resets).
# Ends with SIGINT (PlayCommand handles it gracefully).
#
#   python3 Scripts/loop-memory-sample.py --backend opna \
#       --file TestData/.../mozart_k281_piano_sonata3.mid --seconds 300 \
#       --out /tmp/loopmem-opna.jsonl

import argparse
import json
import os
import re
import selectors
import signal
import subprocess
import sys
import time
from pathlib import Path

STATUS_RE = re.compile(r"^(\d+):(\d{2}) \[(\w+)\]")


def rss_bytes(pid: int) -> int | None:
    try:
        out = subprocess.run(
            ["ps", "-o", "rss=", "-p", str(pid)],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5,
        ).stdout.decode().strip()
        return int(out) * 1024 if out else None
    except Exception:
        return None


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--cli", default=".build/release/midi-cli")
    ap.add_argument("--file", required=True)
    ap.add_argument("--backend", required=True)
    ap.add_argument("--seconds", type=float, default=300)
    ap.add_argument("--loop-count", type=int, default=999)
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    cmd = [
        args.cli, "play", args.file,
        "--backend", args.backend,
        "--loop-count", str(args.loop_count),
    ]
    proc = subprocess.Popen(
        cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1,
    )
    sel = selectors.DefaultSelector()
    sel.register(proc.stdout, selectors.EVENT_READ)
    start = time.time()
    deadline = start + args.seconds
    samples = []
    positions = []
    wraps = 0
    hang = False
    last_line_at = start
    last_pos = None
    next_sample = start
    buf = ""
    while time.time() < deadline:
        if proc.poll() is not None:
            break
        now = time.time()
        if now >= next_sample:
            rss = rss_bytes(proc.pid)
            samples.append({"t": round(now - start, 1), "rssBytes": rss})
            next_sample = now + 10
        if now - last_line_at > 10:
            hang = True
        events = sel.select(timeout=0.5)
        for key, _ in events:
            chunk = os.read(key.fileobj.fileno(), 4096).decode("utf-8", "replace")
            if not chunk:
                continue
            buf += chunk
            while "\n" in buf:
                line, buf = buf.split("\n", 1)
                last_line_at = time.time()
                m = STATUS_RE.match(line)
                if m:
                    pos = int(m.group(1)) * 60 + int(m.group(2))
                    if last_pos is not None and pos < last_pos - 5:
                        wraps += 1
                    last_pos = pos
                    positions.append({"t": round(time.time() - start, 1), "pos": pos, "state": m.group(3)})
    ended_naturally = proc.poll() is not None
    if not ended_naturally:
        proc.send_signal(signal.SIGINT)
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=10)
    wall = time.time() - start

    def rss_at(t_target):
        best = None
        for s in samples:
            if s["rssBytes"] is not None and s["t"] <= t_target:
                best = s["rssBytes"]
        return best

    start_rss = next((s["rssBytes"] for s in samples if s["rssBytes"] is not None), None)
    warm_rss = rss_at(30)
    end_rss = next((s["rssBytes"] for s in reversed(samples) if s["rssBytes"] is not None), None)
    peak_rss = max((s["rssBytes"] for s in samples if s["rssBytes"] is not None), default=None)
    growth = (
        (end_rss - warm_rss)
        if (end_rss is not None and warm_rss is not None)
        else None
    )
    growth_pct = (
        round(100.0 * growth / warm_rss, 2)
        if (growth is not None and warm_rss)
        else None
    )
    summary = {
        "backend": args.backend,
        "file": args.file,
        "wallSeconds": round(wall, 1),
        "endedNaturally": ended_naturally,
        "samples": samples,
        "startRssBytes": start_rss,
        "warm30RssBytes": warm_rss,
        "endRssBytes": end_rss,
        "peakRssBytes": peak_rss,
        "growthAfterWarmupBytes": growth,
        "growthAfterWarmupPct": growth_pct,
        "wraps": wraps,
        "hang": hang,
        "lastPositionSeconds": last_pos,
        "positionSamples": positions[::10],
    }
    Path(args.out).write_text(json.dumps(summary, indent=1) + "\n")
    print(
        f"LOOPMEM backend={args.backend} startMB={None if start_rss is None else round(start_rss/1048576,1)} "
        f"warm30MB={None if warm_rss is None else round(warm_rss/1048576,1)} "
        f"endMB={None if end_rss is None else round(end_rss/1048576,1)} "
        f"peakMB={None if peak_rss is None else round(peak_rss/1048576,1)} "
        f"growthAfterWarmupMB={None if growth is None else round(growth/1048576,1)} "
        f"growthPct={growth_pct} wraps={wraps} hang={hang} wall={round(wall,1)}s natural={ended_naturally}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
