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


# --- Corpus-dir mode (batch 5): mutate real .M files (PLAY5 / DK4). ---
# Output bytes are a pure function of (source content, variant index):
# rng seeded from crc32(source bytes) + variant, so regeneration with the
# same --total reproduces byte-identical files in the same order.


def _u16le(d: bytes, off: int) -> int | None:
    if off + 1 >= len(d):
        return None
    return d[off] | (d[off + 1] << 8)


def _put_u16le(buf: bytearray, off: int, value: int) -> None:
    if 0 <= off and off + 1 < len(buf):
        buf[off] = value & 0xFF
        buf[off + 1] = (value >> 8) & 0xFF


def _detect_format(d: bytes) -> str:
    if len(d) >= 53 and _u16le(d, 1) == 47:
        bank = _u16le(d, 45)
        if bank is not None and bank > 47:
            return "dk4"
    if len(d) >= 26 and _u16le(d, 0) == 6:
        return "play5"
    return "generic"


def _rand_bytes(rng: random.Random, n: int) -> bytes:
    return bytes(rng.randrange(256) for _ in range(n))


def _synth_play5(rng: random.Random) -> bytes:
    fm_count = rng.choice([0, 1, 2, 16, 17])
    ssg_count = rng.choice([0, 1, 2, 16, 17])
    fm = 6
    ssg = fm + 32 * fm_count
    seq = ssg + 8 * ssg_count
    voices = _rand_bytes(rng, (ssg - fm) + (seq - ssg))
    def note_track(with_end: bytes) -> bytes:
        body = bytearray(rng.choice([b"\x84", b"\x90", b"\x81"]))
        for _ in range(rng.randrange(0, 40)):
            body.append(rng.choice([rng.randrange(0x80), 0x84, 0xA0, 0xB0, 0xF2]))
        body += with_end
        return bytes(body)

    pattern = rng.randrange(6)
    bodies = [note_track(rng.choice([b"\xf0", b"\xf1"])) for _ in range(6)]
    if pattern == 1:
        offsets = [20] * 6
        bodies = [bodies[0]] + [b""] * 5
    elif pattern == 2:
        offsets = [20] * 6
        bodies = [b""] * 6
    elif pattern == 3:
        offsets = [120, 100, 80, 60, 40, 20]
    elif pattern == 4:
        offsets = [0xFFFF] * 6
    else:
        offsets = []
        acc = 20
        for b in bodies:
            offsets.append(acc)
            acc += len(b)
    seq_table = bytearray()
    seq_table.append(rng.choice([0, 255, 16, rng.randrange(256)]))
    seq_table.append(rng.randrange(256))
    seq_table.append(rng.randrange(256))
    seq_table += b"\x00" * 5
    for off in offsets:
        seq_table += struct.pack("<H", off & 0xFFFF)
    header = struct.pack("<HHH", fm, ssg, seq)
    return header + voices + bytes(seq_table) + b"".join(bodies)


def _synth_dk4(rng: random.Random) -> bytes:
    tempo = rng.choice([0, 255, rng.randrange(256)])
    bodies = []
    for _ in range(11):
        n = rng.choice([1, 2, 10, 100, 1000])
        body = bytearray(_rand_bytes(rng, max(n - 1, 0)))
        body.append(0x00)
        bodies.append(bytes(body))
    intros = []
    acc = 47
    for b in bodies:
        intros.append(acc)
        acc += len(b)
    bank_offset = acc
    loops = []
    for t in range(11):
        end = intros[t + 1] if t < 10 else bank_offset
        loops.append(rng.choice([0, intros[t], (intros[t] + end) // 2, max(end - 1, intros[t]), end, 9999]))
    voice_count_byte = rng.choice([0, 1, 1, 9, 10, 255])
    physical_voices = 1 if voice_count_byte == 1 else (9 if voice_count_byte == 9 else 1)
    out = bytearray()
    out.append(tempo)
    for t in range(11):
        out += struct.pack("<HH", intros[t], loops[t] & 0xFFFF)
    out += struct.pack("<H", bank_offset)
    out += b"".join(bodies)
    out.append(voice_count_byte)
    out += _rand_bytes(rng, 25 * physical_voices + 5)
    return bytes(out)


def _mutate_header_fields(rng: random.Random, data: bytes, fmt: str) -> bytes:
    buf = bytearray(data)
    choices = [0, 1, 2, 6, 19, 20, 21, 47, 0x7FFF, 0xFFFF, len(data) + 100, max(len(data) - 1, 0)]
    if fmt == "play5":
        for off in (0, 2, 4):
            _put_u16le(buf, off, rng.choice(choices))
        seq = _u16le(data, 4)
        if seq is not None and seq + 20 <= len(data):
            if rng.random() < 0.5:
                buf[seq] = rng.choice([0, 255, rng.randrange(256)])
            for i in range(6):
                _put_u16le(buf, seq + 8 + 2 * i, rng.choice(choices))
    elif fmt == "dk4":
        bank = _u16le(data, 45)
        if bank is not None and bank > 47:
            if rng.random() < 0.4:
                _put_u16le(buf, 45, rng.choice(choices))
            if bank < len(data):
                buf[bank] = rng.choice([0, 1, 9, 10, 255])
        for t in range(11):
            if rng.random() < 0.6:
                _put_u16le(buf, 1 + t * 4, rng.choice(choices))
            if rng.random() < 0.6:
                _put_u16le(buf, 3 + t * 4, rng.choice(choices))
        if rng.random() < 0.3 and len(buf) > 0:
            buf[0] = rng.choice([0, 255, rng.randrange(256)])
    return bytes(buf)


def _mutate_tail(rng: random.Random, data: bytes, fmt: str) -> bytes:
    buf = bytearray(data)
    roll = rng.random()
    if roll < 0.4 and buf:
        buf[-1] = rng.choice([0xF0, 0xF1, 0xFF, 0x00, 0x80])
        return bytes(buf)
    if fmt == "play5":
        seq = _u16le(data, 4)
        if seq is not None and seq + 20 <= len(data):
            off0 = _u16le(data, seq + 8)
            if roll < 0.6 and off0 is not None and seq + off0 < len(buf):
                buf.insert(seq + off0, 0xF1)
                return bytes(buf)
            for i in range(seq, len(buf)):
                if buf[i] in (0xF0, 0xF1):
                    if roll < 0.8:
                        buf[i] = 0xF2
                    else:
                        buf[i + 1 : i + 1] = b"\x84\x30\xf0"
                    return bytes(buf)
    elif fmt == "dk4":
        zeros = [i for i, b in enumerate(data) if b == 0]
        if zeros and roll < 0.7:
            buf[rng.choice(zeros)] = rng.choice([0xF0, 0xF1, 0xFF, 0x80])
            return bytes(buf)
    return bytes(buf)


def _mutate_corpus(rng: random.Random, data: bytes, fmt: str, pool: list[bytes]) -> bytes:
    roll = rng.random()
    if roll < 0.30:
        buf = bytearray(data)
        for _ in range(1 + rng.randrange(8)):
            buf[rng.randrange(len(buf))] = rng.randrange(256)
        return bytes(buf)
    if roll < 0.45:
        frac = rng.choice([0.25, 0.5, 0.75, 1.0])
        cut = int(len(data) * frac) + rng.randrange(-4, 5)
        if len(data) < 2048 and rng.random() < 0.5:
            cut = rng.randrange(len(data) + 1)
        return data[: max(0, min(cut, len(data)))]
    if roll < 0.55:
        return data + _rand_bytes(rng, rng.randrange(1, 512))
    if roll < 0.65:
        buf = bytearray(data)
        src = rng.choice(pool) if pool and rng.random() < 0.5 else data
        if len(src) >= 16 and len(buf) >= 16:
            at = rng.randrange(len(buf) - 8)
            chunk = src[rng.randrange(len(src) - 8) :][:64]
            buf[at : at + len(chunk)] = chunk
        return bytes(buf)
    if roll < 0.85:
        return _mutate_header_fields(rng, data, fmt)
    return _mutate_tail(rng, data, fmt)


def _corpus_mode(args) -> int:
    import zlib

    dirs = [Path(d) for d in args.corpus_dir]
    sources: list[tuple[bytes, str]] = []
    for d in dirs:
        for p in sorted(d.glob("*.M")) + sorted(d.glob("*.m")):
            data = p.read_bytes()
            sources.append((data, _detect_format(data)))
    if not sources:
        print("no .M sources found", file=sys.stderr)
        return 1
    total = args.total
    base, rem = divmod(total, len(sources))
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    pools: dict[str, list[bytes]] = {}
    for data, fmt in sources:
        pools.setdefault(fmt, []).append(data)
    index = 0
    for sidx, (data, fmt) in enumerate(sources):
        variants = base + (1 if sidx < rem else 0)
        src_crc = zlib.crc32(data)
        for v in range(variants):
            rng = random.Random((src_crc ^ (v * 0x9E3779B1)) & 0xFFFFFFFF)
            if v % 5 == 4:
                blob = (_synth_dk4(rng) if fmt == "dk4" else _synth_play5(rng))[:MAX_SIZE]
            else:
                blob = _mutate_corpus(rng, data, fmt, pools.get(fmt, []))[:MAX_SIZE]
            (out / f"c{index:06d}.M").write_bytes(blob)
            index += 1
    print(f"wrote {index} corpus mutants to {out} from {len(sources)} sources")
    return 0
def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--start", type=int, default=0)
    ap.add_argument("--count", type=int, default=20000)
    ap.add_argument(
        "--corpus-dir", action="append", default=[],
        help="mutate real .M files in DIR(s) instead of seed mode",
    )
    ap.add_argument("--total", type=int, default=20000, help="corpus mode: total mutants")
    args = ap.parse_args()
    if args.corpus_dir:
        return _corpus_mode(args)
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
