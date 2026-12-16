// SPDX-License-Identifier: GPL-3.0-or-later
// PLAY5 channel logic, ported from PLAY5.COM so the OPNA backend writes the
// YM2203 registers the driver wrote (FORMAT.md §4 in old_game_music).
//
// The sequencer delivers events on the driver's interrupt instants; this type
// decides which registers each event produces, and runs the stepping the
// driver did on its own clock: one Timer B interrupt advances
// ((acc + tempo) >> 4) + 1 ticks, every tick steps the SSG amplitude
// envelopes, and the interrupt ends with the FM/SSG software envelopes.
// Nothing here allocates after the voices are loaded.

import CYMFM
import MidiEngineCore

struct Play5ChipDriver {
    /// Software envelope (driver 0x4B5E / 0x4BF9). bits of `flags`: 3 enable,
    /// 1 loop (sawtooth) instead of triangle, 2 start from zero instead of depth.
    struct Envelope {
        var flags: UInt8 = 0
        var rate: UInt8 = 0
        var depth: UInt8 = 0
        /// 0 rising, 0xFF falling ([si+0x1a] / [si+0x1d]).
        var phase: UInt8 = 0
        var acc: UInt8 = 0
        var value: UInt8 = 0

        var enabled: Bool { flags & 0x08 != 0 }

        /// Note start (0x466F): enabled and bit 2 clear → at depth, falling.
        mutating func reset() {
            acc = 0
            if enabled, flags & 0x02 == 0 {
                phase = 0xFF
                value = depth
            } else {
                phase = 0
                value = 0
            }
        }

        /// One interrupt. True when the value moved (the caller rewrites its register).
        mutating func step() -> Bool {
            guard enabled else { return false }
            let sum = acc &+ rate
            guard sum >= 16 else {
                acc = sum
                return false
            }
            acc = sum & 0x0F
            let step = UInt8(sum >> 4)  // 1...15: acc ≤ 15, rate up to 240 in the 63 songs
            if phase == 0 {
                value = value &+ step
                if value >= depth {
                    if flags & 0x01 != 0 {
                        acc = 0
                        value = 0
                    } else {
                        phase = 0xFF
                        acc = 0
                        value = depth
                    }
                }
            } else {
                let (difference, borrow) = value.subtractingReportingOverflow(step)
                if borrow {
                    if flags & 0x01 != 0 {
                        acc = 0
                        value = depth
                    } else {
                        phase = 0
                        acc = 0
                        value = 0
                    }
                } else {
                    value = difference
                }
            }
            return true
        }
    }

    struct Channel {
        let index: UInt8  // 0-2 on the chip
        let isSSG: Bool
        /// [si] != 0: counters running, envelopes stepping.
        var active = false
        var voice = -1
        // FM
        var algorithm: UInt8 = 0  // [si+3]
        var keyOnMask: UInt8 = 0  // [si+4]
        var blockBits: UInt8 = 0  // [si+6] & 0x38
        var amplitude = Envelope()
        // both
        var pitch: UInt16 = 0  // [si+5]: F-number or SSG period
        var level: UInt8 = 0  // [si+7]
        var pitchEnvelope = Envelope()
        var held = false  // [si+0x18] != 0: envelope delay running
        // SSG
        var attack: UInt8 = 0
        var decay: UInt8 = 0
        var mixerFlag: UInt8 = 0
        /// [si+0x1a]: 0 idle, 1 attack, 2 sustain, 3 release.
        var ssgState: UInt8 = 0
        var ssgAcc: UInt8 = 0
        var ssgLevel: UInt8 = 0
        /// MIDI key currently sounding; nil once keyed off.
        var soundingKey: UInt8? = nil
    }

    /// Register sink for tests; the chip otherwise.
    var sink: ((UInt8, UInt8) -> Void)? = nil
    private(set) var chip: OpaquePointer? = nil
    private(set) var fmVoices: [UInt8] = []
    private(set) var ssgVoices: [UInt8] = []
    var tempo: UInt8 = 100
    var channels: [Channel] = []
    /// Mixer register shadow ([0x2F2]).
    var mixer: UInt8 = 0x3F
    /// Free-run interrupt phase ([0x2F4]); only the stall fallback advances it.
    private var irqAcc: UInt8 = 0
    init() {
        channels = (0..<6).map { Channel(index: UInt8($0 % 3), isSSG: $0 >= 3) }
    }

    mutating func attach(chip: OpaquePointer?) { self.chip = chip }

    /// Voice tables from the song blob. Invalid counts leave the tables empty.
    mutating func loadVoices(fm: [UInt8], ssg: [UInt8], tempo: UInt8) {
        fmVoices = fm.count % 32 == 0 ? fm : []
        ssgVoices = ssg.count % 8 == 0 ? ssg : []
        self.tempo = tempo
    }

    /// Back to the state right after the driver's stop: nothing active.
    mutating func silence() {
        for index in channels.indices {
            channels[index].active = false
            channels[index].soundingKey = nil
            channels[index].ssgState = 0
            channels[index].ssgLevel = 0
            channels[index].ssgAcc = 0
            channels[index].amplitude = Envelope()
            channels[index].pitchEnvelope = Envelope()
            channels[index].held = false
        }
        mixer = 0x3F
        irqAcc = 0
    }

    // MARK: - Events (each one is a token start, key-off or envelope gate)

    /// 0x44F2 / 0x46BB: the voice registers load as soon as the index appears.
    mutating func programChange(_ channel: Int, _ voice: UInt8) {
        guard channels.indices.contains(channel) else { return }
        var c = channels[channel]
        if c.isSSG {
            let base = Int(voice) * 8
            guard base + 8 <= ssgVoices.count else { return }
            c.voice = Int(voice)
            c.attack = ssgVoices[base]
            c.decay = ssgVoices[base + 1]
            c.pitchEnvelope.flags = ssgVoices[base + 2]
            c.pitchEnvelope.rate = ssgVoices[base + 3]
            c.pitchEnvelope.depth = ssgVoices[base + 4]
            c.mixerFlag = ssgVoices[base + 5]
            if c.mixerFlag & 0x02 != 0 { write(0x06, ssgVoices[base + 6]) }
        } else {
            let base = Int(voice) * 32
            guard base + 32 <= fmVoices.count else { return }
            c.voice = Int(voice)
            let v = fmVoices
            c.algorithm = v[base] & 0x07
            write(0xB0 &+ c.index, v[base])
            for op in 0..<4 { write(0x30 &+ UInt8(op * 4) &+ c.index, v[base + 1 + op]) }
            let carriers = Play5.carrierMask[Int(c.algorithm)]
            // Carriers start silent (0x7F); the level write at key-on fills them in.
            for op in 0..<4 {
                let tl = (carriers >> op) & 1 == 1 ? UInt8(0x7F) : v[base + 5 + op]
                write(0x40 &+ UInt8(op * 4) &+ c.index, tl)
            }
            // Register blocks in the driver's order (0x4545-0x4556): every
            // KS/AR, every AM/DR, every SR, every SL/RR.
            for op in 0..<4 { write(0x50 &+ UInt8(op * 4) &+ c.index, v[base + 9 + op]) }
            for op in 0..<4 { write(0x60 &+ UInt8(op * 4) &+ c.index, v[base + 13 + op]) }
            for op in 0..<4 { write(0x70 &+ UInt8(op * 4) &+ c.index, v[base + 17 + op]) }
            for op in 0..<4 { write(0x80 &+ UInt8(op * 4) &+ c.index, v[base + 21 + op]) }
            c.keyOnMask = v[base + 25] | c.index
            c.amplitude.flags = v[base + 26]
            c.amplitude.rate = v[base + 27]
            c.amplitude.depth = v[base + 28]
            c.pitchEnvelope.flags = v[base + 29]
            c.pitchEnvelope.rate = v[base + 30]
            c.pitchEnvelope.depth = v[base + 31]
        }
        channels[channel] = c
    }

    /// Token start of a note: pitch set, envelopes reset unless it continues
    /// a slur, then the [si] == 1 pass (frequency, level, key on).
    mutating func noteOn(
        _ channel: Int, key: UInt8, velocity: UInt8, legato: Bool, quarterTone: Bool
    ) {
        guard channels.indices.contains(channel) else { return }
        var c = channels[channel]
        c.level = c.isSSG ? velocity >> 3 : Play5.volumeLevel[Int(velocity >> 3)]
        let (block, code) = pitchCode(key: key, quarterTone: quarterTone, ssg: c.isSSG)
        if c.isSSG {
            // Driver 0x470A: two increments, so octave + 2 shifts.
            c.pitch = Play5.ssgPeriod[code] >> (block + 2)
        } else {
            c.pitch = Play5.fnum[code] & 0x7FF
            // [si+6] & 0x38 of the stored word: octave 7 wraps to 0 in the driver.
            c.blockBits = UInt8(((block + 1) << 3) & 0x38)
        }
        if !legato {
            if c.isSSG {
                c.pitchEnvelope.reset()
                c.ssgLevel = 0
                c.ssgAcc = 0
            } else {
                c.amplitude.reset()
                c.pitchEnvelope.reset()
            }
        }
        c.active = true
        if c.isSSG {
            writePeriod(c)
            writeAmplitude(c)
            if !legato {
                c.ssgState = 1
                var pattern = Play5.mixerPattern[Int(c.mixerFlag & 3)]
                var keep: UInt8 = 0xF6
                for _ in 0..<c.index {
                    pattern = pattern << 1
                    keep = keep << 1 | 1
                }
                mixer = (mixer & keep) | pattern
                write(0x07, mixer)
            }
            ssgStep(&c)  // folded: the driver's (C) pass steps this same tick
        } else {
            writeFrequency(c)
            writeTotalLevel(c)
            if !legato { write(0x28, c.keyOnMask) }
        }
        c.soundingKey = key
        channels[channel] = c
    }

    /// The [si] == 1 pass of a rest or a same-pitch tie: frequency and level
    /// with the current volume, nothing keyed. A rest still counts as an
    /// active token: counters run and the envelope pass keeps stepping.
    mutating func retouch(_ channel: Int, velocity: UInt8) {
        guard channels.indices.contains(channel) else { return }
        var c = channels[channel]
        c.level = c.isSSG ? velocity >> 3 : Play5.volumeLevel[Int(velocity >> 3)]
        c.active = true
        if c.isSSG {
            writePeriod(c)
            writeAmplitude(c)
            ssgStep(&c)  // folded: attack/release continues through the rest
        } else {
            writeFrequency(c)
            writeTotalLevel(c)
        }
        channels[channel] = c
    }

    /// Key-off: FM writes 0x28 at once, SSG switches to release and steps.
    mutating func noteOff(_ channel: Int, key: UInt8) {
        guard channels.indices.contains(channel), channels[channel].soundingKey == key else {
            return
        }
        var c = channels[channel]
        if c.isSSG {
            c.ssgState = 3
            ssgStep(&c)
        } else {
            write(0x28, c.index)
        }
        c.soundingKey = nil
        channels[channel] = c
    }

    mutating func setHeld(_ channel: Int, _ held: Bool) {
        guard channels.indices.contains(channel) else { return }
        channels[channel].held = held
    }
    mutating func setActive(_ channel: Int, _ active: Bool) {
        guard channels.indices.contains(channel) else { return }
        channels[channel].active = active
    }
    mutating func allSoundOff() {
        for index in channels.indices {
            var c = channels[index]
            if c.isSSG {
                c.ssgLevel = 0
                writeAmplitude(c)
            } else {
                write(0x28, c.index)
            }
        }
        write(0x07, 0x3F)
        silence()
    }

    // MARK: - Clock

    /// Step markers from the converter: the eventless ticks' share of the
    /// driver's per-tick amplitude stepping (event ticks fold theirs into
    /// the note events).
    mutating func stepSSG(_ channel: Int, ticks: Int) {
        guard channels.indices.contains(channel), channels[channel].isSSG else { return }
        for _ in 0..<ticks { ssgStep(&channels[channel]) }
    }

    /// One channel's share of the Timer B envelope pass (driver 0x4990):
    /// software envelopes step, then frequency and level are rewritten.
    /// Idle channels are skipped, as the driver skips [si] == 0.
    mutating func envelopePass(_ channel: Int) {
        guard channels.indices.contains(channel) else { return }
        var c = channels[channel]
        guard c.active, !c.held else { return }
        _ = c.pitchEnvelope.step()
        if c.isSSG {
            writePeriod(c)
        } else {
            if c.amplitude.step() { writeTotalLevel(c) }
            writeFrequency(c)
        }
        channels[channel] = c
    }

    /// Stall fallback: the ticks' SSG stepping without the envelope pass
    /// (pause and tails; markers own every pass mid-song, so sharing it
    /// here would double-step). Stepping follows the envelope state, not
    /// the active flag: a channel deactivated at its last token still has
    /// its EOT-released tail to decay, or it freezes audibly forever.
    mutating func advanceStall() {
        irqAcc = irqAcc &+ tempo
        let ticks = Int(irqAcc >> 4) + 1
        irqAcc &= 0x0F
        for _ in 0..<ticks {
            for index in channels.indices where channels[index].isSSG {
                ssgStep(&channels[index])
            }
        }
    }

    /// Transport silence for an SSG channel (mute/stop): the stream's
    /// release tail will never arrive, so cut straight to silent.
    mutating func killSSG(_ channel: Int) {
        guard channels.indices.contains(channel), channels[channel].isSSG else { return }
        var c = channels[channel]
        c.ssgLevel = 0
        c.ssgState = 0
        c.ssgAcc = 0
        c.soundingKey = nil
        c.active = false
        writeAmplitude(c)
        channels[channel] = c
    }

    /// 0x4DAA: attack ramps to the level and holds; release is the decay rate.
    private func ssgStep(_ c: inout Channel) {
        guard c.ssgState == 1 || c.ssgState == 3 else { return }
        let sum = c.ssgAcc &+ (c.ssgState == 1 ? c.attack : c.decay)
        guard sum >= 16 else {
            c.ssgAcc = sum
            return
        }
        c.ssgAcc = sum & 0x0F
        let step = UInt8(sum >> 4)
        if c.ssgState == 1 {
            c.ssgLevel = c.ssgLevel &+ step
            if c.ssgLevel >= c.level {
                c.ssgAcc = 0
                c.ssgState = 2
                c.ssgLevel = c.level
            }
        } else {
            let (difference, borrow) = c.ssgLevel.subtractingReportingOverflow(step)
            if borrow {
                c.ssgAcc = 0
                c.ssgState = 0
                c.ssgLevel = 0
            } else {
                c.ssgLevel = difference
            }
        }
        writeAmplitude(c)
    }

    // MARK: - Registers

    /// 0x4ACF. A4 before A0: the low half applies the latched block.
    private func writeFrequency(_ c: Channel) {
        let f = c.pitch > c.pitchEnvelope.value ? c.pitch - UInt16(c.pitchEnvelope.value) : 0
        write(0xA4 &+ c.index, c.blockBits | UInt8((f >> 8) & 0x07))
        write(0xA0 &+ c.index, UInt8(f & 0xFF))
    }

    /// 0x4AFE: 63 − (level − amplitude envelope), carriers only.
    private func writeTotalLevel(_ c: Channel) {
        let loud = c.level > c.amplitude.value ? c.level - c.amplitude.value : 0
        let tl = 0x3F &- loud
        let carriers = Play5.carrierMask[Int(c.algorithm)]
        for op in 0..<4 where (carriers >> op) & 1 == 1 {
            write(0x40 &+ UInt8(op * 4) &+ c.index, tl)
        }
    }

    /// 0x4D4C: fine then coarse period, pitch envelope subtracted.
    private func writePeriod(_ c: Channel) {
        let p = c.pitch > c.pitchEnvelope.value ? c.pitch - UInt16(c.pitchEnvelope.value) : 0
        write(c.index &* 2, UInt8(p & 0xFF))
        write(c.index &* 2 &+ 1, UInt8((p >> 8) & 0x0F))
    }

    /// 0x4D71.
    private func writeAmplitude(_ c: Channel) { write(0x08 &+ c.index, c.ssgLevel) }

    private func write(_ address: UInt8, _ data: UInt8) {
        if let sink { sink(address, data) } else if let chip { cym2203_write(chip, address, data) }
    }

    /// MIDI key → (octave, pitch code). Code 5 is the F-number table's
    /// quarter-tone; the SSG table has plain F there, so both take code 5.
    private func pitchCode(key: UInt8, quarterTone: Bool, ssg: Bool) -> (Int, Int) {
        let semitones = max(0, Int(key) - 24)
        let block = semitones / 12
        let semitone = semitones % 12
        let code: Int
        if semitone <= 4 {
            code = semitone
        } else if semitone == 5 {
            code = quarterTone ? 5 : 6
        } else {
            code = semitone + 1
        }
        return (min(block, 7), code)
    }
}
