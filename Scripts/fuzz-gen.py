#!/usr/bin/env python3
# Deterministic fuzz corpus generator for the load-pipeline audit (batch 4).
# Every file is a pure function of its seed: regenerating with the same
# seed range reproduces byte-identical inputs.
#
#   python3 Scripts/fuzz-gen.py --out DIR --start 0 --count 20000
#
# Half the seeds mutate small valid templates (bit flips, truncation,
# splices, wild headers — mirroring ParserFuzzTests' mutateOne); the other
# half are structure-aware boundary files (header lies, SMPTE divisions,
# max-VLQ stacks, running-status abuse, unpaired notes, extreme
# tempo/time-signature values, truncated/unterminated SysEx, RIFF size
# lies, zero-track Type 2, ...). All outputs capped at 1 MiB.

import argparse
import random
import struct
import sys
from pathlib import Path

MAX_SIZE = 1024 * 1024


def vlq(value: int) -> bytes:
    value = max(0, min(value, 0x0FFFFFFF))
    out = bytearray([value & 0x7F])
    value >>= 7
    while value:
        out.insert(0, 0x80 | (value & 0x7F))
        value >>= 7
    return bytes(out)


def smf(fmt: int, division: int, tracks: list[bytes], declared_ntrks: int | None = None) -> bytes:
    n = len(tracks) if declared_ntrks is None else declared_ntrks
    header = b"MThd" + struct.pack(">IHHH", 6, fmt, n, division)
    body = b"".join(b"MTrk" + struct.pack(">I", len(t)) + t for t in tracks)
    return header + body


def track_template() -> bytes:
    ev = bytearray()
    ev += vlq(0) + b"\xff\x51\x03" + struct.pack(">I", 500000)[1:]
    ev += vlq(0) + b"\xff\x03\x05Piano"
    ev += vlq(0) + bytes([0x90, 60, 100])
    ev += vlq(0) + bytes([0xB0, 0, 8])
    ev += vlq(480) + bytes([0x80, 60, 64])
    ev += vlq(0) + b"\xf0\x08\x41\x10\x42\x12\x40\x00\x7f\x00\x41\xf7"
    ev += vlq(0) + b"\xff\x2f\x00"
    return bytes(ev)


def templates() -> list[bytes]:
    t0 = track_template()
    t1 = vlq(0) + b"\xff\x21\x01\x01" + vlq(0) + bytes([0x99, 36, 100]) + vlq(240) + b"\xff\x2f\x00"
    smf0 = smf(0, 480, [t0])
    smf1 = smf(1, 480, [t0, t1])
    # Minimal RIFF/RMID wrapper around smf0.
    payload = b"RMID" + b"data" + struct.pack("<I", len(smf0)) + smf0
    if len(smf0) % 2:
        payload += b"\x00"
    rmi = b"RIFF" + struct.pack("<I", len(payload)) + payload
    return [smf0, smf1, rmi]


def mutate(rng: random.Random, corpus: list[bytes]) -> bytes:
    kind = rng.randrange(8)
    if kind == 0:
        roll = rng.randrange(100)
        length = (
            rng.randrange(512) + 1
            if roll < 75
            else (513 + rng.randrange(8 * 1024) if roll < 95 else 65537 + rng.randrange(256 * 1024))
        )
        return bytes(rng.randrange(256) for _ in range(length))
    if kind == 1:
        data = bytearray(rng.choice(corpus))
        for _ in range(1 + rng.randrange(8)):
            data[rng.randrange(len(data))] = rng.randrange(256)
        return bytes(data)
    if kind == 2:
        base = rng.choice(corpus)
        return base[: rng.randrange(len(base) + 1)]
    if kind == 3:
        data = bytearray(rng.choice(corpus))
        at = rng.randrange(len(data) + 1)
        data[at:at] = bytes(rng.randrange(256) for _ in range(1 + rng.randrange(64)))
        return bytes(data)
    if kind == 4:
        return rng.choice(corpus) + bytes(rng.randrange(256) for _ in range(rng.randrange(256)))
    if kind == 5:
        out = bytearray(b"MThd" + struct.pack(">I", rng.randrange(40)))
        out += bytes(rng.randrange(256) for _ in range(6))
        out += b"MTrk" + struct.pack(">I", rng.randrange(300))
        out += bytes(rng.randrange(256) for _ in range(rng.randrange(300)))
        return bytes(out)
    if kind == 6:
        data = bytearray(rng.randrange(256) for _ in range(64 + rng.randrange(256)))
        for _ in range(1 + rng.randrange(4)):
            at = rng.randrange(max(len(data) - 8, 1))
            data[at : at + 4] = b"MTrk"
        return bytes(data)
    out = bytearray()
    for _ in range(4 + rng.randrange(32)):
        out.append(rng.choice([0xF0, 0xF7, 0xFF, 0x90, 0x00]))
        out += bytes(rng.randrange(256) for _ in range(rng.randrange(12)))
    return bytes(out)


MAX_VLQ = b"\xff\xff\xff\x7f"


def structural(rng: random.Random, corpus: list[bytes]) -> tuple[bytes, str]:
    fmt = rng.choice([0, 1, 2, 2, 1, 3, 0xFFFF])
    division = rng.choice(
        [0, 1, 480, 0x7FFF, 0xE728, 0xE700, 0xE880, 0xFFFF, 96, 0x8000]
    )
    ntracks = rng.choice([0, 1, 1, 2, 3]) if fmt == 2 else rng.choice([1, 1, 2, 3])
    declared = rng.choice([None, None, ntracks, 0, ntracks + 1, max(ntracks - 1, 0), 300])

    tracks: list[bytes] = []
    for t in range(ntracks):
        ev = bytearray()
        # delta-time abuse: max VLQ stacks
        if rng.random() < 0.25:
            ev += MAX_VLQ * rng.randrange(1, 6)
        use_running = rng.random() < 0.3
        last_status = None

        def emit(status: int, data: bytes) -> None:
            nonlocal last_status
            ev.extend(vlq(rng.choice([0, 0, 0, 1, 120, 480, 0x0FFFFFFF if rng.random() < 0.05 else 0])))
            if use_running and last_status == status and rng.random() < 0.7:
                ev.extend(data)
            else:
                ev.append(status)
                ev.extend(data)
            last_status = status

        def meta(mtype: int, payload: bytes, declared_len: int | None = None) -> None:
            nonlocal last_status
            ev.extend(vlq(0))
            ev.append(0xFF)
            ev.append(mtype)
            ev.extend(vlq(len(payload) if declared_len is None else declared_len))
            ev.extend(payload)
            last_status = None

        events_left = rng.randrange(4, 60)
        for _ in range(events_left):
            roll = rng.random()
            ch = rng.randrange(16)
            if roll < 0.30:
                emit(0x90 | ch, bytes([rng.choice([0, 60, 127, rng.randrange(128)]), rng.choice([0, 1, 127])]))
            elif roll < 0.45:
                emit(0x80 | ch, bytes([rng.choice([60, 127, rng.randrange(128)]), 64]))
            elif roll < 0.55:
                cc = rng.choice([0, 32, 120, 121, 122, 123, 126, 127, 101, 100, 6, 38, 0x60, 0x61, rng.randrange(128)])
                emit(0xB0 | ch, bytes([cc, rng.choice([0, 1, 127, rng.randrange(128)])]))
            elif roll < 0.62:
                emit(0xE0 | ch, bytes([rng.choice([0, 127]), rng.choice([0, 127])]))
            elif roll < 0.68:
                meta(rng.choice([0x51, 0x58, 0x59, 0x54, 0x01, 0x7F, rng.randrange(128)]),
                     bytes(rng.randrange(256) for _ in range(rng.choice([0, 1, 3, 4, 8]))))
            elif roll < 0.74:
                # tempo extremes through proper meta
                tempo = rng.choice([0, 1, 0xFFFFFF, 500000])
                payload = struct.pack(">I", tempo)[1:]
                meta(0x51, payload)
            elif roll < 0.80:
                payload = rng.choice([b"\xf0\x43\x10\x41\x1e\x00", b"\x41\x10\x42\x12\x40\x00\x7f\x00\x41\xf7",
                                      b"\x7f\x09\x01\xf7", b"\x41\x10\x42\x12\x30\x00\x00\x00\x00\x00\x00\x00\x00\xf7"])
                ev.extend(vlq(0))
                ev.append(0xF0)
                ev.extend(vlq(len(payload)))
                ev.extend(payload)
                last_status = None
            elif roll < 0.84:
                ev.extend(vlq(0) + b"\xf7" + vlq(rng.randrange(4)) + bytes(rng.randrange(256) for _ in range(rng.randrange(4))))
                last_status = None
            elif roll < 0.88:
                # unterminated / oversized SysEx
                payload = bytes(rng.randrange(256) for _ in range(rng.choice([10, 1000, 20000])))
                ev.extend(vlq(0) + b"\xf0" + vlq(len(payload)) + payload)
                last_status = None
            elif roll < 0.92:
                meta(0x54, b"")  # channel prefix (empty-ish)
                ev.extend(vlq(0) + b"\xff\x20\x01" + bytes([rng.choice([0, 15, 16, 255])]))
            else:
                emit(0xA0 | ch, bytes([rng.randrange(128), rng.randrange(128)]))
            if len(ev) > 300_000:
                break
        # End-of-track variants
        eot_roll = rng.random()
        if eot_roll < 0.55:
            ev += vlq(0) + b"\xff\x2f\x00"
        elif eot_roll < 0.7:
            ev += vlq(0) + b"\xff\x2f\x00" + vlq(0) + b"\xff\x2f\x00"  # double EOT
        elif eot_roll < 0.8:
            ev += vlq(0) + b"\xff\x2f\x02AB"  # EOT with payload length
        # else: missing EOT entirely
        tracks.append(bytes(ev))

    body = smf(fmt, division, tracks, declared)
    if rng.random() < 0.18:
        # RIFF/RMID wrap with lies.
        payload = bytearray(b"RMID")
        if rng.random() < 0.7:
            lie = rng.choice([0, 1, len(body) - 5 if len(body) > 5 else 0, len(body) + 100, 0xFFFFFFFF])
            payload += b"data" + struct.pack("<I", lie) + body
        else:
            payload += b"JUNK" + struct.pack("<I", 4) + b"XXXX"
        riff_size = rng.choice([len(payload), 0, len(payload) + 999, 0xFFFFFFFF])
        return b"RIFF" + struct.pack("<I", riff_size) + bytes(payload), "riff"
    if rng.random() < 0.1 and len(body) > 20:
        body = body[: rng.randrange(14, len(body))]  # truncation
    if rng.random() < 0.08:
        body += bytes(rng.randrange(256) for _ in range(rng.randrange(1, 512)))  # trailing junk
    return body, "struct"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--start", type=int, default=0)
    ap.add_argument("--count", type=int, default=20000)
    args = ap.parse_args()
    corpus = templates()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    for seed in range(args.start, args.start + args.count):
        rng = random.Random(0xC04FEE + seed)
        if seed % 2 == 0:
            data = mutate(rng, corpus)
            name = f"m{seed:06d}.mid"
        else:
            data, kind = structural(rng, corpus)
            name = f"s{seed:06d}.{'rmi' if kind == 'riff' else 'mid'}"
        data = data[:MAX_SIZE]
        (out / name).write_bytes(data)
    print(f"wrote {args.count} files to {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
