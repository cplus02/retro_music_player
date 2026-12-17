#!/usr/bin/env python3
"""Convert elf PLAY5 .M music files (PC-98, 3 FM + 3 SSG) to Standard MIDI Files.

Usage:
    play5tomidi.py [--out DIR] [--bpm N] [--loops N] [--transpose N] [--no-fx] FILE.M ...
    play5tomidi.py --dump FILE.M

Every timing/pitch rule here follows the original driver (PLAY5.COM ver1.00, int F2h), which was
disassembled; FORMAT.md next to this script documents the evidence.
"""
import argparse
import bisect
import math
import os
import struct
import sys

PPQ = 96  # driver ticks per quarter note (duration table: whole note = 384 ticks)

# Duration codes 0x80..0x94 -> ticks: MML note type, +1 = dotted, +2 = triplet.
LEN_TICKS = (384, 576, 256, 192, 288, 128, 96, 144, 64, 48, 72,
             32, 24, 36, 16, 12, 18, 8, 6, 9, 4)
# Note code -> 11-bit OPN F-number at octave nibble 0 (block 1 = C1), or SSG tone period (>> octave+2).
FNUM = (618, 655, 694, 735, 779, 805, 825, 874, 926, 981, 1040, 1102, 1167, 1167)
SPERIOD = (0x1D8C, 0x1BF0, 0x1A5C, 0x18E2, 0x1776, 0x1624, 0x1624, 0x14EC,
           0x13C0, 0x12A4, 0x1196, 0x109E, 0x0FC0, 0x0EC6)
VOL_LEVEL = (1, 2, 4, 8, 11, 16, 20, 24, 32, 40, 43, 48, 52, 56, 59, 63)  # aX volume -> loudness 0..63

# Timer: OPN Timer B = 0xA7 on a YM2203 at 3,993,600 Hz (prescaler 6, 12 operators; ymfm timing model).
ISR_HZ = 3_993_600 / (16 * (256 - 0xA7) * 12 * 6)

REST = 0x0E
DUR_HI = 0x94
DEFAULT_GATE = 14   # most common 0xCX value; used when a track never sets it before a note
BEND_RANGE = 12     # semitones of MIDI pitch-bend range requested via RPN 0


def semitone(code):
    """Low nibble of a note byte -> semitones above C, from the driver's F-number table (0x448C):
    0-4 = C..E, 5 = a quarter-tone between E and F (rendered as F), 6-12 = F..B. 13 reads one entry past
    the table, which is B's own F-number, so B# sounds as B."""
    return (0, 1, 2, 3, 4, 5, 5, 6, 7, 8, 9, 10, 11, 11)[code]


def midi_note(byte):
    # Chip-true: PLAY5.COM 0x45B1 does inc dh, so the chip block is the .M octave + 1.
    # Octave 3 is block 4 = middle C (F 618 at block 4 -> 261.52 Hz, MIDI 60).
    return 24 + 12 * (byte >> 4) + semitone(byte & 0x0F)


def tick_step(total):
    """Driver 0x460C: the gate/delay step is 0 below 16 ticks."""
    q = total >> 4
    return 0 if q == 0 else q + 1


def gate_ticks(total, gate):
    """Driver: total minus (15 - gate) steps; floored at 1 only when it goes negative."""
    bx = total
    for _ in range(15 - gate):
        bx -= tick_step(total)
        if bx < 0:
            return 1
    return bx


class FMVoice:
    def __init__(self, raw):
        self.fb_alg = raw[0]
        self.dt_ml, self.tl, self.ks_ar, self.am_dr, self.sr, self.sl_rr = (
            raw[1:5], raw[5:9], raw[9:13], raw[13:17], raw[17:21], raw[21:25])
        self.pan = raw[25]
        self.amp_env = (raw[26], raw[27], raw[28])     # software tremolo: flags, rate, depth
        self.pitch_env = (raw[29], raw[30], raw[31])   # software vibrato / pitch sweep: flags, rate, depth

    def describe(self):
        def ops(vals, f):
            return ",".join(f(v) for v in vals)
        return (f"FB/ALG={self.fb_alg >> 4}/{self.fb_alg & 7} DT/ML={ops(self.dt_ml, lambda v: f'{v >> 4}.{v & 15}')} "
                f"TL={ops(self.tl, str)} KS/AR={ops(self.ks_ar, lambda v: f'{v >> 6}.{v & 63}')} "
                f"AM/DR={ops(self.am_dr, lambda v: f'{v >> 7}.{v & 127}')} SR={ops(self.sr, str)} "
                f"SL/RR={ops(self.sl_rr, lambda v: f'{v >> 4}.{v & 15}')} pan={self.pan:02x} "
                f"ampEnv={self.amp_env[0]:02x}/{self.amp_env[1]}/{self.amp_env[2]} "
                f"pitchEnv={self.pitch_env[0]:02x}/{self.pitch_env[1]}/{self.pitch_env[2]}")
    def gm_program(self):
        """Nearest General MIDI family for GM playback: derived from the algorithm, brightness
        (modulator levels + feedback) and how fast the carriers decay. Approximate by nature."""
        alg = self.fb_alg & 7
        ar = [x & 31 for x in self.ks_ar]
        dr = [x & 31 for x in self.am_dr]
        carriers = {0: [3], 1: [3], 2: [3], 3: [3], 4: [2, 3],
                    5: [1, 2, 3], 6: [1, 2, 3], 7: [0, 1, 2, 3]}[alg]
        bright = sum(x & 15 for x in self.dt_ml) + 2 * (self.fb_alg >> 4)
        fast = max(ar[i] for i in carriers) >= 28          # near-instant attack
        pluck = min(dr[i] for i in carriers) <= 8          # fast decay: percussive
        if self.amp_env[0] & 8 and self.amp_env[1] >= 0x80:   # slow software amplitude sweep
            return 91 if bright > 20 else 89               # pad / strings
        if alg in (5, 6, 7) or pluck:
            return 81 if bright > 20 else 73               # saw / flute
        if fast:
            return 81 if bright > 24 else 80               # saw lead / square lead
        return 49 if bright > 16 else 48                   # strings / orchestra hit

class SSGVoice:
    def __init__(self, raw):
        self.attack, self.decay = raw[0], raw[1]
        self.pitch_env = (raw[2], raw[3], raw[4])
        self.mixer, self.noise = raw[5], raw[6]   # mixer: 0 tone+noise, 1 tone, 2 noise, 3 off

    def describe(self):
        kind = {0: "tone+noise", 1: "tone", 2: "noise", 3: "off"}.get(self.mixer, "?")
        return (f"attack={self.attack} decay={self.decay} pitchEnv={self.pitch_env[0]:02x}/"
                f"{self.pitch_env[1]}/{self.pitch_env[2]} mixer={kind} noise={self.noise}")


class Token:
    __slots__ = ("note", "dur", "vol", "voice", "gate", "delay", "slur")


class Track:
    def __init__(self, data, origin):
        st = dict(dur=12, vol=None, voice=None, gate=None, delay=0)
        slur = False
        self.tokens = []
        self.end = None
        for pc, b in enumerate(data):
            if b < 0x80:
                t = Token()
                t.note, t.dur, t.vol, t.voice, t.gate, t.delay, t.slur = (
                    b, st["dur"], st["vol"], st["voice"], st["gate"], st["delay"], slur)
                self.tokens.append(t)
                slur = False
            elif b <= DUR_HI:
                st["dur"] = b & 0x1F
            elif 0xA0 <= b <= 0xAF:
                st["vol"] = b & 0x0F
            elif 0xB0 <= b <= 0xBF:
                st["voice"] = b & 0x0F
            elif 0xC0 <= b <= 0xCF:
                st["gate"] = b & 0x0F
            elif 0xD0 <= b <= 0xDF:
                st["delay"] = b & 0x0F
            elif b == 0xE0:
                slur = True
            elif b in (0xF0, 0xF1):
                self.end = b
                break
            else:
                raise ValueError(f"{origin}+{pc}: unknown command {b:#04x}")
        if self.end is None:
            raise ValueError(f"{origin}: missing terminator")

    def ticks(self):
        return sum(LEN_TICKS[t.dur] for t in self.tokens)


class Song:
    def __init__(self, path):
        with open(path, "rb") as fh:
            b = fh.read()
        self.name = os.path.basename(path)
        if len(b) < 26:
            raise ValueError(f"{self.name}: too short")
        fm_off, ssg_off, seq_off = struct.unpack_from("<HHH", b, 0)
        if not (6 <= fm_off <= ssg_off <= seq_off <= len(b)) or (ssg_off - fm_off) % 32 or (seq_off - ssg_off) % 8:
            raise ValueError(f"{self.name}: bad header offsets {fm_off:#x}/{ssg_off:#x}/{seq_off:#x}")
        self.voices = [FMVoice(b[o:o + 32]) for o in range(fm_off, ssg_off, 32)]
        self.ssg_voices = [SSGVoice(b[o:o + 8]) for o in range(ssg_off, seq_off, 8)]
        self.tempo, self.beats, self.unit = b[seq_off], b[seq_off + 1], b[seq_off + 2]
        ptrs = struct.unpack_from("<6H", b, seq_off + 8)
        self.tracks = []
        for i, p in enumerate(ptrs):
            start = seq_off + p
            end = seq_off + ptrs[i + 1] if i < 5 else len(b)
            if not (seq_off + 20 <= start <= end <= len(b)):
                raise ValueError(f"{self.name}: bad track {i} pointer {p:#x}")
            self.tracks.append(Track(b[start:end], f"{self.name} T{i}"))

    def time_signature(self):
        """seq[1], seq[2] are an authoring-time signature mark the driver never reads: beats, and a
        note value as a power of two (2 = quarter, 3 = eighth). None when no beats are marked."""
        return (self.beats, self.unit) if self.beats else None

    def bpm(self):
        return ISR_HZ * (1 + self.tempo / 16) * 60 / PPQ

    def isr_ticks(self, end_tick):
        """Ticks at which each timer interrupt finishes; the driver advances ((acc+tempo)>>4)+1 ticks per IRQ."""
        out, tick, acc = [], 0, 0
        while tick < end_tick:
            acc += self.tempo
            tick += (acc >> 4) + 1
            acc &= 15
            out.append(tick)
        return out


# ---------------------------------------------------------------- dump

def dump(song):
    sig = song.time_signature()
    out = [f"{song.name}: {len(song.voices)} FM voices, {len(song.ssg_voices)} SSG voices, "
           f"tempo byte {song.tempo} -> {song.bpm():.2f} BPM, "
           f"signature mark {sig[0]}/{1 << sig[1]}" if sig else
           f"{song.name}: {len(song.voices)} FM voices, {len(song.ssg_voices)} SSG voices, "
           f"tempo byte {song.tempo} -> {song.bpm():.2f} BPM, no signature mark"]
    out += [f"  FM voice {i:2d}: {v.describe()}" for i, v in enumerate(song.voices)]
    out += [f"  SSG voice {i:2d}: {v.describe()}" for i, v in enumerate(song.ssg_voices)]
    for ti, t in enumerate(song.tracks):
        kind = "loop" if t.end == 0xF1 else "stop"
        out.append(f"  track {ti} ({'FM' if ti < 3 else 'SSG'} ch{ti % 3}): {len(t.tokens)} notes/rests, "
                   f"{t.ticks()} ticks ({t.ticks() / 384:g} whole notes), end={kind}")
        tick = 0
        for tok in t.tokens:
            e = Ev(tick, tok, ti < 3)
            name = "rest" if tok.note == REST else f"{midi_note(tok.note):3d}"
            out.append(f"    {tick:6d} {name}{'~' if tok.slur else ' '} len={e.total:3d} off=+{e.off - tick:3d} "
                       f"v{tok.vol if tok.vol is not None else '-'} voice={tok.voice} delay={tok.delay}")
            tick += e.total
    return "\n".join(out)


# ---------------------------------------------------------------- events

class Ev:
    __slots__ = ("tick", "total", "off", "note", "vol", "voice", "delay", "slur")

    def __init__(self, tick, tok, fm):
        self.tick = tick
        self.total = LEN_TICKS[tok.dur]
        g = gate_ticks(self.total, tok.gate if tok.gate is not None else DEFAULT_GATE)
        if fm:
            # FM falls back to the last tick (the total==1 rule).
            self.off = tick + (min(g, self.total - 1) if g >= 1 else self.total - 1)
        else:
            # SSG has no fallback: a gate at/past the total, or zero, never
            # fires, so the tone sustains into the next token (off = end).
            self.off = tick + g if 1 <= g <= self.total - 1 else tick + self.total
        self.note, self.vol, self.voice, self.slur = tok.note, tok.vol, tok.voice, tok.slur
        self.delay = tok.delay * tick_step(self.total)


def expand(track, loops, fm):
    """Tokens -> timed events; a looping track repeats on its own length (the driver loops per track)."""
    evs, base = [], 0
    for _ in range(loops if track.end == 0xF1 else 1):
        tick = base
        for tok in track.tokens:
            e = Ev(tick, tok, fm)
            evs.append(e)
            tick += e.total
        base = tick
    return evs


class Gen:
    """Driver software generator: triangle (loop flag clear) or repeating sawtooth (loop flag set)."""

    def __init__(self):
        self.params = (0, 0, 0)
        self.phase = self.acc = self.value = 0

    def note_start(self):
        flags = self.params[0]
        self.acc = 0
        if flags & 8 and not flags & 2:      # retrigger: start at full depth, falling
            self.phase, self.value = 0xFF, self.params[2]
        else:                                # disabled or flag bit 1: start from zero, rising
            self.phase, self.value = 0, 0

    def step(self):
        flags, rate, depth = self.params
        if not flags & 8:
            return self.value
        self.acc += rate
        if self.acc < 16:
            return self.value
        inc = self.acc >> 4
        self.acc &= 15
        if self.phase == 0:
            self.value += inc
            if self.value >= depth:
                self.acc = 0
                if flags & 1:
                    self.value = 0
                else:
                    self.phase, self.value = 0xFF, depth
        else:
            self.value -= inc
            if self.value < 0:
                self.acc = 0
                if flags & 1:
                    self.value = depth
                else:
                    self.phase, self.value = 0, 0
        return self.value


def velocity(level):
    return max(1, min(127, round(127 * (level / 63) ** 0.75)))


def expression(value):
    """The driver's TL unit is 0.75 dB; CC11 is a linear gain."""
    return max(0, min(127, round(127 * 10 ** (-0.0375 * value))))


def pitch_bend_cents(note, value, fm):
    if fm:
        f = FNUM[note & 0x0F]
        return 1200 * math.log2(max(1, f - value) / f)
    p = SPERIOD[note & 0x0F] >> ((note >> 4) + 2)
    return -1200 * math.log2(max(1, p - value) / p)


def clamp(n, lo, hi):
    return max(lo, min(hi, n))


def build_channel(song, ti, evs, fx, transpose):
    """One track -> sorted (tick, order, bytes); order 0 control, 1 note-off, 2 note-on."""
    fm = ti < 3
    ch = ti + 1
    out = []
    state = {"voice": None, "sv": None, "cc11": 127, "bend": 8192}
    active = {}   # (channel, note) -> on tick

    def ctrl(tick, channel, b3, val):
        out.append((tick, 0, bytes([0xB0 | (channel - 1), b3, val])))

    def note_on(tick, channel, note, vel):
        if (channel, note) in active:
            note_off(tick, channel, note)
        out.append((tick, 2, bytes([0x90 | (channel - 1), note, vel])))
        active[(channel, note)] = tick

    def note_off(tick, channel, note):
        out.append((tick, 1, bytes([0x80 | (channel - 1), note, 0])))
        active.pop((channel, note), None)

    def set_voice(e, emit=True):
        if e.voice is not None and e.voice != state["voice"]:
            state["voice"] = e.voice
            if emit and fm:
                out.append((e.tick, 0, bytes([0xC0 | (ch - 1), song.voices[e.voice].gm_program()])))
                out.append((e.tick, 0, meta(0x06, f"FM voice {e.voice}".encode())))
            state["sv"] = None if fm else song.ssg_voices[e.voice]

    def pitch(e):
        return clamp(midi_note(e.note) + transpose, 0, 127)

    def sound(e):
        """(channel, note, velocity) for an event under the current voice; channel None = silent."""
        if fm:
            return ch, pitch(e), velocity(VOL_LEVEL[e.vol] if e.vol is not None else 24)
        sv = state["sv"]
        if sv is None or sv.mixer == 3:
            return None, None, 0
        if sv.mixer == 2:   # noise -> GM percussion: closed hat for tight noise, open hat otherwise
            return 10, 42 if sv.noise < 16 else 46, clamp((e.vol or 0) * 8, 1, 127)
        return ch, pitch(e), clamp((e.vol or 0) * 8, 1, 127)

    ctrl(0, ch, 7, 100)
    ctrl(0, ch, 101, 0)
    ctrl(0, ch, 100, 0)
    ctrl(0, ch, 6, BEND_RANGE)
    ctrl(0, ch, 38, 0)
    if not fm:
        out.append((0, 0, bytes([0xC0 | (ch - 1), 80])))  # Lead 1 (square) ~= SSG tone

    def emit_fx(tick, e, a, b):
        if fm:
            v = expression(a)
            if v != state["cc11"]:
                state["cc11"] = v
                ctrl(tick, ch, 11, v)
        if e.note == REST or (not fm and state["sv"] is not None and state["sv"].mixer == 2):
            return
        cents = pitch_bend_cents(e.note, b, fm)
        val = clamp(round(8192 + cents * 8192 / (BEND_RANGE * 100)), 0, 16383)
        if val != state["bend"]:
            state["bend"] = val
            out.append((tick, 0, bytes([0xE0 | (ch - 1), val & 127, val >> 7])))

    # ---- notes: 0xE0 before an event slurs it into the next one, which then sounds without a new attack
    i = 0
    while i < len(evs):
        e = evs[i]
        set_voice(e)
        j = i
        while j + 1 < len(evs) and evs[j].slur:
            j += 1
        if e.note != REST:
            sounding = None
            chn, note, vel = sound(e)
            if chn is not None:
                note_on(e.tick, chn, note, vel)
                sounding = (chn, note)
            for q in evs[i + 1:j + 1]:
                set_voice(q)
                if q.note != REST:
                    chq, noteq, velq = sound(q)
                    if chq is not None and (chq, noteq) != sounding:
                        if sounding:
                            note_off(q.tick, *sounding)
                        note_on(q.tick, chq, noteq, velq)
                        sounding = (chq, noteq)
            if sounding:
                note_off(evs[j].off, *sounding)
        i = j + 1

    # ---- software tremolo (CC11) and pitch envelope (pitch bend), stepped once per timer interrupt
    if fx and evs:
        state["voice"] = None
        state["sv"] = None
        gen_a, gen_b = Gen(), Gen()
        starts = [e.tick for e in evs]
        first = 0
        for it in song.isr_ticks(starts[-1] + evs[-1].total):
            for e in evs[first:bisect.bisect_left(starts, it)]:
                set_voice(e, False)
                if e.voice is not None:
                    gen_a.params = song.voices[e.voice].amp_env if fm else (0, 0, 0)
                    gen_b.params = (song.voices[e.voice] if fm else song.ssg_voices[e.voice]).pitch_env
                gen_a.note_start()
                gen_b.note_start()
                emit_fx(e.tick, e, gen_a.value, gen_b.value)
            first = bisect.bisect_left(starts, it)
            k = bisect.bisect_right(starts, it - 1) - 1
            if k < 0:
                continue
            e = evs[k]
            if it - e.tick >= e.total or it - 1 - e.tick < e.delay:
                continue
            emit_fx(it, e, gen_a.step(), gen_b.step())

    for (channel, note) in list(active):
        note_off(max((e.off for e in evs), default=0), channel, note)
    out.sort(key=lambda x: (x[0], x[1]))
    return out


# ---------------------------------------------------------------- MIDI writing

def varlen(n):
    out = [n & 0x7F]
    n >>= 7
    while n:
        out.append(0x80 | (n & 0x7F))
        n >>= 7
    return bytes(reversed(out))


def meta(kind, payload):
    return b"\xff" + bytes([kind]) + varlen(len(payload)) + payload


def serialize_track(items):
    """[(tick, bytes)] -> track chunk; every event, the first meta included, gets a delta time."""
    data, last = b"", 0
    for tick, msg in items:
        data += varlen(max(0, tick - last)) + msg
        last = max(last, tick)
    return b"MTrk" + struct.pack(">I", len(data)) + data


def build_midi(song, bpm, loops, transpose, fx):
    chans, totals = [], []
    for ti, t in enumerate(song.tracks):
        evs = expand(t, loops, ti < 3)
        chans.append(build_channel(song, ti, evs, fx, transpose))
        totals.append(max((e.tick + e.total for e in evs), default=0))
    total = max(totals)
    end_meta = meta(0x2F, b"")
    text = [f"tempo byte {song.tempo}; BPM {bpm:g}; loops {loops}; PPQ 96 = PLAY5 ticks",
            "tracks 0-2 = FM ch0-2 (GM program inferred per FM voice), tracks 3-5 = SSG ch0-2 (program 80, noise on ch10)",
            "CC11 = driver tremolo envelope, pitch bend = driver pitch envelope, RPN 0 bend range = 12"]
    text += [f"FM voice {i}: {v.describe()}" for i, v in enumerate(song.voices)]
    text += [f"SSG voice {i}: {v.describe()}" for i, v in enumerate(song.ssg_voices)]
    cond = [(0, meta(0x03, f"PLAY5 {song.name}".encode("ascii", "replace"))),
            (0, meta(0x51, struct.pack(">I", round(60_000_000 / bpm))[1:]))]
    sig = song.time_signature()
    if sig:
        cond.append((0, meta(0x58, bytes([sig[0], sig[1], 24, 8]))))
    cond += [(0, meta(0x01, "\n".join(text).encode("ascii", "replace"))), (total, end_meta)]
    out = [b"MThd" + struct.pack(">IHHH", 6, 1, 1 + len(chans), PPQ), serialize_track(cond)]
    for ti, ev in enumerate(chans):
        out.append(serialize_track([(0, meta(0x03, f"T{ti} {'FM' if ti < 3 else 'SSG'}{ti % 3}".encode()))]
                                   + [(tick, msg) for tick, _, msg in ev] + [(total, end_meta)]))
    return b"".join(out)
def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("inputs", nargs="+")
    ap.add_argument("--out", default="out", help="output directory (default: out)")
    ap.add_argument("--bpm", type=float, help="override tempo (default: derived from the tempo byte, see FORMAT.md)")
    ap.add_argument("--loops", type=int, default=1, help="passes for tracks ending in a loop (default 1)")
    ap.add_argument("--transpose", type=int, default=0, help="semitones to add to every note")
    ap.add_argument("--no-fx", action="store_true", help="omit tremolo/pitch envelopes (CC11 / pitch bend)")
    ap.add_argument("--dump", action="store_true", help="print a decoded listing instead of writing MIDI")
    args = ap.parse_args(argv)
    if args.loops < 1:
        ap.error("--loops must be >= 1")
    if not args.dump:
        os.makedirs(args.out, exist_ok=True)
    for path in args.inputs:
        song = Song(path)
        if args.dump:
            print(dump(song))
            continue
        bpm = args.bpm or song.bpm()
        midi = build_midi(song, bpm, args.loops, args.transpose, not args.no_fx)
        dest = os.path.join(args.out, os.path.splitext(song.name)[0] + ".mid")
        with open(dest, "wb") as fh:
            fh.write(midi)
        print(f"{song.name} -> {dest}  bpm={bpm:.1f} ticks={[t.ticks() for t in song.tracks]}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
