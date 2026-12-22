#!/usr/bin/env python3
# SPDX-License-Identifier: CC0-1.0
"""Generate original, license-clean MIDI fixtures into TestData/Licensed/.

Everything here is composed/written by this script (no third-party music, no
samples), released under CC0-1.0, and each file carries that notice in a MIDI
Copyright meta event. Deterministic: re-running yields byte-identical files.

Usage: python3 -I Scripts/gen-testdata.py [output-dir]
"""
import os
import struct
import sys

COPYRIGHT = b"CC0-1.0 Public Domain Dedication - MIDIPlayer test fixture"
PPQ = 480


# ----------------------------------------------------------------- primitives
def vlq(n):
    out = [n & 0x7F]
    n >>= 7
    while n:
        out.append((n & 0x7F) | 0x80)
        n >>= 7
    return bytes(reversed(out))


def roland_cs(body):
    return (128 - (sum(body) % 128)) % 128


def roland(model, dev, addr, data):
    """Roland DT1: F0 41 dev model 12 addr data cs F7."""
    body = bytes(addr) + bytes(data)
    return bytes([0xF0, 0x41, dev] + model + [0x12]) + body + bytes([roland_cs(body), 0xF7])


GS = [0x42]
MT32 = [0x16]

GM1_ON = bytes([0xF0, 0x7E, 0x7F, 0x09, 0x01, 0xF7])
GM_OFF = bytes([0xF0, 0x7E, 0x7F, 0x09, 0x02, 0xF7])
GM2_ON = bytes([0xF0, 0x7E, 0x7F, 0x09, 0x03, 0xF7])
GS_RESET = roland(GS, 0x10, [0x40, 0x00, 0x7F], [0x00])
SC88_MODE1 = roland(GS, 0x10, [0x00, 0x00, 0x7F], [0x01])
XG_ON = bytes([0xF0, 0x43, 0x10, 0x4C, 0x00, 0x00, 0x7E, 0x00, 0xF7])
MT32_RESET = roland(MT32, 0x10, [0x7F, 0x00, 0x00], [0x00])


class Track:
    def __init__(self):
        self.ev = []  # (tick, order, bytes)
        self.n = 0

    def add(self, tick, data):
        self.ev.append((tick, self.n, bytes(data)))
        self.n += 1

    def meta(self, tick, typ, data):
        self.add(tick, bytes([0xFF, typ]) + vlq(len(data)) + data)

    def name(self, text, tick=0):
        self.meta(tick, 0x03, text.encode("ascii"))

    def tempo(self, tick, bpm):
        self.meta(tick, 0x51, int(60_000_000 / bpm).to_bytes(3, "big"))

    def timesig(self, tick, num=4, den=2):
        self.meta(tick, 0x58, bytes([num, den, 24, 8]))

    def sysex(self, tick, msg):
        assert msg[0] == 0xF0 and msg[-1] == 0xF7
        self.add(tick, bytes([0xF0]) + vlq(len(msg) - 1) + msg[1:])

    def cc(self, tick, ch, ctl, val):
        self.add(tick, [0xB0 | ch, ctl, val])

    def pc(self, tick, ch, prog):
        self.add(tick, [0xC0 | ch, prog])

    def note(self, tick, ch, key, dur, vel=90):
        self.add(tick, [0x90 | ch, key, vel])
        self.add(tick + dur, [0x80 | ch, key, 0])

    def bytes(self, running_status=False, end_tick=None):
        evs = sorted(self.ev, key=lambda e: (e[0], e[1]))
        last = evs[-1][0] if evs else 0
        if end_tick is not None:
            last = max(last, end_tick)
        out = bytearray()
        t = 0
        prev_status = None
        for tick, _, d in evs:
            out += vlq(tick - t)
            t = tick
            st = d[0]
            if running_status and 0x80 <= st < 0xF0 and st == prev_status:
                out += d[1:]
            else:
                out += d
            prev_status = st if 0x80 <= st < 0xF0 else None
        out += vlq(max(0, last - t)) + bytes([0xFF, 0x2F, 0x00])
        return b"MTrk" + struct.pack(">I", len(out)) + bytes(out)


def smf(tracks, fmt=1, division=PPQ, running_status=False):
    head = b"MThd" + struct.pack(">IHHH", 6, fmt, len(tracks), division)
    return head + b"".join(t.bytes(running_status) for t in tracks)


def conductor(title, bpm=120):
    t = Track()
    t.name(title)
    t.meta(0, 0x02, COPYRIGHT)
    t.timesig(0)
    t.tempo(0, bpm)
    return t


# ------------------------------------------------------------- original music
# 16 bars of a simple I-VI-IV-V style loop in A minor. Original, trivial.
BAR = PPQ * 4
PROG = [(57, [57, 60, 64]), (53, [53, 57, 60]), (48, [48, 52, 55]), (55, [55, 59, 62])]  # Am F C G
MEL = [  # (beat offset, key, beats) per 4-bar phrase, repeated with variation
    [(0, 76, 1), (1, 79, 1), (2, 81, 2)],
    [(0, 77, 1), (1, 81, 1), (2, 84, 2)],
    [(0, 79, 1), (1, 76, 1), (2, 72, 2)],
    [(0, 74, 1), (1, 71, 1), (2, 79, 2)],
]


def music(melody_ch, chord_ch, bass_ch, drum_ch, bars=16, drum_key_map=None):
    """Return dict[channel] -> Track events builder (callable to apply)."""
    dk = drum_key_map or {"kick": 36, "snare": 38, "hat": 42, "ohat": 46, "crash": 49}

    def apply(tr_by_ch):
        for bar in range(bars):
            root, chord = PROG[bar % 4]
            base = bar * BAR
            # Bass: root, fifth
            tr_by_ch[bass_ch].note(base, bass_ch, root - 24 if root > 52 else root - 12, PPQ * 2 - 20, 88)
            tr_by_ch[bass_ch].note(base + PPQ * 2, bass_ch, root - 17 if root > 52 else root - 5, PPQ * 2 - 20, 80)
            # Chords: whole-bar pad
            for k in chord:
                tr_by_ch[chord_ch].note(base, chord_ch, k, BAR - 40, 64)
            # Melody on bars 4..15
            if bar >= 4:
                for beat, key, dur in MEL[bar % 4]:
                    tr_by_ch[melody_ch].note(base + beat * PPQ, melody_ch, key, dur * PPQ - 30, 96)
            # Drums
            for b in range(4):
                tk = base + b * PPQ
                tr_by_ch[drum_ch].note(tk, drum_ch, dk["hat"], PPQ // 4, 70)
                tr_by_ch[drum_ch].note(tk + PPQ // 2, drum_ch, dk["hat"], PPQ // 4, 55)
            tr_by_ch[drum_ch].note(base, drum_ch, dk["kick"], PPQ // 2, 110)
            tr_by_ch[drum_ch].note(base + PPQ * 2, drum_ch, dk["kick"], PPQ // 2, 100)
            tr_by_ch[drum_ch].note(base + PPQ, drum_ch, dk["snare"], PPQ // 2, 100)
            tr_by_ch[drum_ch].note(base + PPQ * 3, drum_ch, dk["snare"], PPQ // 2, 100)
            if bar % 4 == 0:
                tr_by_ch[drum_ch].note(base, drum_ch, dk["crash"], PPQ, 90)

    return apply


def song(title, setup, melody=(0, 73), chords=(1, 48), bass=(2, 33), drum_ch=9, fmt=1,
         drum_keys=None, bars=16, extra_setup=None, bank_msb=None, bank_lsb=None):
    """Build a 4-track type-1 song. `setup(cond, tracks)` injects resets/SysEx."""
    cond = conductor(title)
    trs = {c: Track() for c in (melody[0], chords[0], bass[0], drum_ch)}
    trs[melody[0]].name("Lead")
    trs[chords[0]].name("Pad")
    trs[bass[0]].name("Bass")
    trs[drum_ch].name("Drums")
    setup(cond, trs)
    for ch, prog in (melody, chords, bass):
        trs[ch].pc(1, ch, prog)
    music(melody[0], chords[0], bass[0], drum_ch, bars, drum_keys)(trs)
    return smf([cond] + [trs[c] for c in (melody[0], chords[0], bass[0], drum_ch)], fmt)


# ------------------------------------------------------------------- standards
def gm1():
    def setup(cond, t):
        cond.sysex(0, GM1_ON)

    return song("GM1 demo", setup)


def gm2():
    def setup(cond, t):
        cond.sysex(0, GM2_ON)
        # GM2 Global Parameter Control: reverb type = Hall 2
        cond.sysex(10, bytes([0xF0, 0x7F, 0x7F, 0x04, 0x05, 0x01, 0x01, 0x01, 0x01, 0x01, 0x00, 0x04, 0xF7]))
        # Master Fine Tuning +0 (14-bit centre), Master Coarse 0
        cond.sysex(20, bytes([0xF0, 0x7F, 0x7F, 0x04, 0x03, 0x00, 0x40, 0xF7]))
        # GM2 melodic variation banks (MSB 121) on lead + pad; drum bank MSB 120 on ch10
        t[0].cc(0, 0, 0, 121); t[0].cc(0, 0, 32, 1)  # lead: variation 1
        t[1].cc(0, 1, 0, 121); t[1].cc(0, 1, 32, 0)
        t[2].cc(0, 2, 0, 121); t[2].cc(0, 2, 32, 0)
        t[9].cc(0, 9, 0, 120); t[9].cc(0, 9, 32, 0)
        t[9].pc(1, 9, 8)  # GM2 Room kit
        # RPN 0 pitch-bend range = 12 semitones on the lead
        for ctl, v in ((101, 0), (100, 0), (6, 12), (38, 0), (101, 127), (100, 127)):
            t[0].cc(2, 0, ctl, v)

    return song("GM2 demo", setup, melody=(0, 4))


def gs():
    def setup(cond, t):
        cond.sysex(0, GS_RESET)
        cond.sysex(5, roland(GS, 0x10, [0x40, 0x00, 0x04], [0x78]))      # master volume
        cond.sysex(10, roland(GS, 0x10, [0x40, 0x01, 0x30], [0x04]))     # reverb type: hall 2
        cond.sysex(15, roland(GS, 0x10, [0x40, 0x01, 0x33], [0x50]))     # reverb level
        # SC-88 capital/variation tones via bank select MSB (GS variation numbers)
        t[0].cc(0, 0, 0, 8); t[0].cc(0, 0, 32, 0)    # variation 8
        t[1].cc(0, 1, 0, 16); t[1].cc(0, 1, 32, 0)
        t[2].cc(0, 2, 0, 0)
        t[9].pc(1, 9, 25)                            # TR-808 kit (SC-55 map: 25)

    return song("GS demo", setup, melody=(0, 4))


def sc88():
    def setup(cond, t):
        cond.sysex(0, SC88_MODE1)
        cond.sysex(5, GS_RESET)
        t[0].cc(0, 0, 0, 1); t[0].cc(0, 0, 32, 0)
        t[9].pc(1, 9, 16)                            # Power kit

    return song("SC-88 mode demo", setup, melody=(0, 80))


def xg():
    def setup(cond, t):
        cond.sysex(0, XG_ON)
        cond.sysex(5, bytes([0xF0, 0x43, 0x10, 0x4C, 0x02, 0x01, 0x00, 0x01, 0x00, 0xF7]))  # reverb HALL 1
        cond.sysex(8, bytes([0xF0, 0x43, 0x10, 0x4C, 0x02, 0x01, 0x20, 0x01, 0x00, 0xF7]))  # chorus type
        t[0].cc(0, 0, 0, 0); t[0].cc(0, 0, 32, 1)    # XG normal voice variation LSB 1
        t[1].cc(0, 1, 0, 0); t[1].cc(0, 1, 32, 0)
        t[2].cc(0, 2, 0, 0); t[2].cc(0, 2, 32, 0)
        t[9].cc(0, 9, 0, 127); t[9].cc(0, 9, 32, 0)  # XG drum kit bank MSB 127
        t[9].pc(1, 9, 0)                             # Standard kit

    return song("XG demo", setup, melody=(0, 4))


def mt32():
    d = lambda addr, data: roland(MT32, 0x10, addr, data)

    def setup(cond, t):
        cond.sysex(0, MT32_RESET)
        cond.sysex(10, d([0x10, 0x00, 0x0D], [1, 2, 3, 4, 5, 6, 7, 8, 9]))    # parts 1-8 -> ch2-9, rhythm ch10
        cond.sysex(15, d([0x10, 0x00, 0x00], [4, 4, 4, 4, 4, 4, 4, 2, 2]))     # partial reserve (32 total)
        cond.sysex(20, d([0x10, 0x00, 0x01], [0, 5, 3]))                       # reverb mode/time/level
        cond.sysex(25, d([0x10, 0x00, 0x16], [90]))                            # master volume
        cond.sysex(30, d([0x20, 0x00, 0x00], list(b"CC0 MT-32 test fixture")[:20]))  # LCD message (20 chars)

    # MT-32 parts live on ch2-9; rhythm on ch10. MT-32 patch numbers: 0 Acou Piano 1, 8 Elec Piano 1,
    # 48 Fantasy, 64 Acou Bass 1.
    return song("MT-32 demo", setup, melody=(1, 8), chords=(2, 48), bass=(3, 64), drum_ch=9)


# ------------------------------------------------------------------ container/format variants
def tiny_song(title, setup=None, notes=((60, 0), (64, 1), (67, 2), (72, 3)), bpm=120):
    tr = Track()
    tr.name(title)
    tr.meta(0, 0x02, COPYRIGHT)
    tr.tempo(0, bpm)
    tr.pc(0, 0, 0)
    if setup:
        setup(tr)
    for key, beat in notes:
        tr.note(beat * PPQ, 0, key, PPQ - 40, 90)
    return tr


def type0_running_status():
    tr = tiny_song("Type 0 running status", lambda t: t.sysex(0, GM1_ON))
    return smf([tr], fmt=0, running_status=True)


def type2_songs():
    tracks = []
    for i, (title, bpm) in enumerate((("Song A", 100), ("Song B", 140), ("Song C", 90))):
        tr = tiny_song(title, bpm=bpm, notes=((60 + i * 2, 0), (64 + i * 2, 1), (67 + i * 2, 2)))
        tracks.append(tr)
    return smf(tracks, fmt=2)


def smpte():
    # 25 fps, 40 ticks/frame => 1000 ticks/s; one note per second.
    div = ((-25) & 0xFF) << 8 | 40
    out = Track()
    out.name("SMPTE 25fps")
    out.meta(0, 0x02, COPYRIGHT)
    out.pc(0, 0, 0)
    for i, key in enumerate((60, 64, 67, 72)):
        out.note(i * 1000, 0, key, 900, 90)
    return smf([out], fmt=0, division=div)


def multiport():
    cond = conductor("Two ports (32 ch)")
    ta, tb = Track(), Track()
    for tr, port, prog in ((ta, 0, 0), (tb, 1, 48)):
        tr.meta(0, 0x21, bytes([port]))
        tr.name("Port %s" % "AB"[port])
        tr.pc(0, 0, prog)
        for i, key in enumerate((60, 64, 67, 72)):
            tr.note(i * PPQ, 0, key + (0 if port == 0 else -12), PPQ - 40, 90)
    cond.sysex(0, GM1_ON)
    return smf([cond, ta, tb])


def sysex_split():
    """GS Reset sent as F0 .. F7-continuation packets spread over two ticks."""
    tr = tiny_song("SysEx continuation")
    full = GS_RESET[1:-1]
    first, rest = full[:4], full[4:]
    tr.add(0, bytes([0xF0]) + vlq(len(first)) + first)
    tr.add(2, bytes([0xF7]) + vlq(len(rest) + 1) + rest + b"\xF7")
    return smf([tr], fmt=0)


def tempo_changes():
    tr = tiny_song("Tempo map", notes=tuple((60 + (i % 8), i) for i in range(16)))
    for i, bpm in enumerate((60, 90, 120, 180)):
        tr.tempo(i * 4 * PPQ, bpm)
    return smf([tr], fmt=0)


def loop_markers():
    tr = tiny_song("Loop markers", notes=tuple((60 + (i % 8), i) for i in range(16)))
    tr.meta(4 * PPQ, 0x06, b"loopStart")
    tr.cc(4 * PPQ, 0, 111, 0)  # RPG Maker style loop start
    tr.meta(12 * PPQ, 0x06, b"loopEnd")
    tr.cc(12 * PPQ, 0, 111, 127)
    return smf([tr], fmt=0)


def karaoke(encoding, syllables, title):
    tr = Track()
    tr.meta(0, 0x03, b"Words")
    tr.meta(0, 0x01, b"@KMIDI KARAOKE FILE")
    tr.meta(0, 0x01, b"@LENG")  # language: English
    tr.meta(0, 0x01, b"@T" + title.encode(encoding))
    tr.meta(0, 0x01, b"@T" + COPYRIGHT)
    for i, s in enumerate(syllables):
        tr.meta(i * PPQ, 0x05, (("/" if i == 0 else "") + s).encode(encoding))
    mel = Track()
    mel.name("Melody")
    mel.tempo(0, 90)
    mel.pc(0, 0, 0)
    for i, key in enumerate((60, 62, 64, 65, 67, 69, 71, 72)[: len(syllables)]):
        mel.note(i * PPQ, 0, key, PPQ - 40, 90)
    return smf([mel, tr])


def kar_en():
    return karaoke("ascii", ["Hel-", "lo ", "from ", "the ", "test ", "fix-", "ture ", "song"], "English test")


def kar_big5():
    return karaoke("big5", ["測", "試", "歌", "詞", "繁", "體", "中", "文"], "繁體中文測試")


def kar_sjis():
    return karaoke("shift_jis", ["テ", "ス", "ト", "歌", "詞", "日", "本", "語"], "日本語テスト")


def riff_chunk(cid, payload):
    pad = b"\x00" if len(payload) % 2 else b""
    return cid + struct.pack("<I", len(payload)) + payload + pad


def rmi(info_first=True, odd_title=False):
    mid = smf([tiny_song("RMI payload", lambda t: t.sysex(0, GM1_ON))], fmt=0)
    title = b"RMI test (odd)" + b"!" if odd_title else b"RMI test"
    info = riff_chunk(b"LIST", b"INFO" + riff_chunk(b"INAM", title + b"\x00")
                      + riff_chunk(b"ICOP", COPYRIGHT + b"\x00"))
    data = riff_chunk(b"data", mid)
    body = b"RMID" + ((info + data) if info_first else (data + info))
    return b"RIFF" + struct.pack("<I", len(body)) + body


def truncated():
    b = song("Truncated", lambda c, t: c.sysex(0, GM1_ON), bars=4)
    return b[: len(b) * 2 // 3]


def bad_running_status():
    """Data bytes before any status byte inside a track (parser must recover)."""
    tr = bytearray()
    tr += bytes([0x00, 0x3C, 0x40])  # running status with no prior status
    tr += bytes([0x00, 0x90, 0x3C, 0x40, 0x60, 0x80, 0x3C, 0x00, 0x00, 0xFF, 0x2F, 0x00])
    return b"MThd" + struct.pack(">IHHH", 6, 0, 1, PPQ) + b"MTrk" + struct.pack(">I", len(tr)) + bytes(tr)


def output_level():
    """One second for setup, four 8-second sections, one second for release."""
    t = conductor("RMP Output Level Reference v1")
    # No reset or master SysEx. Use channels 2-4 and 10 so MT-32 can receive
    # the same notes, although its patch map differs from General MIDI.
    for ch, program in ((1, 0), (2, 48), (3, 33), (9, None)):
        if program is not None:
            t.pc(0, ch, program)
        for ctl, value in ((7, 100), (11, 127), (10, 64), (91, 0), (93, 0), (94, 0)):
            t.cc(0, ch, ctl, value)

    start = 2 * PPQ
    roots = (60, 65, 67, 60)
    for section, label in enumerate((b"Velocity", b"Sustain", b"Drums", b"Ensemble")):
        base = start + section * 4 * BAR
        t.meta(base, 0x06, label)
        for bar, root in enumerate(roots):
            tick = base + bar * BAR
            if section == 0:
                for beat, key in enumerate((60, 64, 67, 72)):
                    t.note(tick + beat * PPQ, 1, key, 3 * PPQ // 4, (48, 72, 96, 120)[bar])
            if section in (1, 3):
                for interval in (0, 4, 7):
                    t.note(tick, 2, root + interval, BAR - PPQ // 4, 80)
            if section in (2, 3):
                for beat in range(4):
                    t.note(tick + beat * PPQ, 9, 36 if beat % 2 == 0 else 38, PPQ // 4, 96)
                    t.note(tick + beat * PPQ + PPQ // 2, 9, 42, PPQ // 4, 72)
            if section == 3:
                for beat, interval in enumerate((0, 4, 7, 4)):
                    t.note(tick + beat * PPQ, 1, root + interval, 3 * PPQ // 4, 96)
                    t.note(tick + beat * PPQ, 3, root - 24, 3 * PPQ // 4, 88)
    t.meta(start + 16 * BAR + 2 * PPQ, 0x06, b"End")
    return smf([t], fmt=0)


def no_reset():
    return song("No reset marker", lambda c, t: None)


FILES = {
    "calibration/output_level.mid": output_level,
    "standards/gm1_demo.mid": gm1,
    "standards/gm2_demo.mid": gm2,
    "standards/gs_demo.mid": gs,
    "standards/sc88_mode_demo.mid": sc88,
    "standards/xg_demo.mid": xg,
    "standards/mt32_demo.mid": mt32,
    "standards/no_reset_unmarked.mid": no_reset,
    "formats/smf_type0_running_status.mid": type0_running_status,
    "formats/smf_type2_songs.mid": type2_songs,
    "formats/smf_smpte_25fps.mid": smpte,
    "formats/multiport_32ch.mid": multiport,
    "formats/sysex_continuation.mid": sysex_split,
    "formats/tempo_changes.mid": tempo_changes,
    "formats/loop_markers.mid": loop_markers,
    "formats/karaoke_en.kar": kar_en,
    "formats/karaoke_big5_zh.kar": kar_big5,
    "formats/karaoke_shiftjis_ja.kar": kar_sjis,
    "formats/rmi_info_before_data.rmi": lambda: rmi(True),
    "formats/rmi_data_before_info_odd_pad.rmi": lambda: rmi(False, True),
    "edge/truncated_track.mid": truncated,
    "edge/data_byte_without_status.mid": bad_running_status,
}

if __name__ == "__main__":
    root = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "..", "TestData", "Licensed", "generated")
    for rel, fn in FILES.items():
        path = os.path.join(root, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(fn())
        print("wrote", rel)
