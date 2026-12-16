// SPDX-License-Identifier: GPL-3.0-or-later
// Dragon Knight 4 (Witch MUSIC.BIN v0.38) channel logic targeting the shared
// YM2203 (OPNA) chip instance. Nothing allocates after voices are loaded.

import CYMFM
import Foundation
import MidiEngineCore

struct DK4ChipDriver {
    /// Fixed 4-slot storage avoiding heap arrays on the render thread.
    struct SlotBytes {
        var s0: UInt8 = 0
        var s1: UInt8 = 0
        var s2: UInt8 = 0
        var s3: UInt8 = 0

        subscript(_ slot: Int) -> UInt8 {
            get {
                switch slot {
                case 0: s0
                case 1: s1
                case 2: s2
                default: s3
                }
            }
            set {
                switch slot {
                case 0: s0 = newValue
                case 1: s1 = newValue
                case 2: s2 = newValue
                default: s3 = newValue
                }
            }
        }
    }

    struct Channel {
        let index: UInt8  // 0-2 on the chip
        let isSSG: Bool
        var voice = -1
        var pan: UInt8 = 0xC0
        var algorithm: UInt8 = 0
        /// Base TL per hardware slot (0=0x40, 1=0x44, 2=0x48, 3=0x4C).
        var baseTL = SlotBytes()
        var level: Int = 15
        var detune: Int16 = 0
        var vibratoMode: UInt8 = 0
        var vibratoPhase: Double = 0
        var ssgEnvelopeOff = false
        var mixerConfigured = false
        var soundingKey: UInt8? = nil
    }

    /// Register sink for tests; the shared YM2203 chip otherwise.
    var sink: ((UInt8, UInt8) -> Void)? = nil
    private(set) var chip: OpaquePointer? = nil
    private(set) var fmVoices: [UInt8] = []
    var calibration: DK4.Calibration = .default
    var channels: [Channel] = []
    /// SSG mixer register shadow (0x07). Bits 0-2 tone disable, 3-5 noise disable.
    var mixer: UInt8 = 0x3F

    init() {
        channels = (0..<6).map { Channel(index: UInt8($0 % 3), isSSG: $0 >= 3) }
    }

    mutating func attach(chip: OpaquePointer?) { self.chip = chip }

    var hasVoices: Bool { !fmVoices.isEmpty }

    var hasActiveVibrato: Bool {
        channels.contains { $0.soundingKey != nil && $0.vibratoMode > 0 }
    }

    mutating func loadVoices(fm: [UInt8], calibration: DK4.Calibration = .default) {
        fmVoices = fm.count % 25 == 0 ? fm : []
        self.calibration = calibration
    }

    mutating func silence() {
        for index in channels.indices {
            channels[index].soundingKey = nil
            channels[index].vibratoMode = 0
            channels[index].vibratoPhase = 0
            channels[index].detune = 0
            channels[index].ssgEnvelopeOff = false
            channels[index].pan = 0xC0
            channels[index].mixerConfigured = false
            channels[index].level = channels[index].isSSG ? 15 : calibration.fmReferenceLevel
        }
        mixer = 0x3F
    }

    // MARK: - Events

    mutating func programChange(_ channel: Int, _ voice: UInt8) {
        guard channels.indices.contains(channel) else { return }
        var c = channels[channel]
        c.voice = Int(voice)
        if c.isSSG {
            // The decoder expands SSG presets into per-tick level changes.
            channels[channel] = c
            return
        }
        let base = Int(voice) * 25
        guard base + 25 <= fmVoices.count else {
            channels[channel] = c
            return
        }
        let layout = calibration.fmVoiceLayout
        let opOrder = calibration.fmOpOrder.count == 4 ? calibration.fmOpOrder : [0, 1, 2, 3]
        let fbAlg = fmVoices[base + layout.fbAlgOffset]
        c.algorithm = fbAlg & 0x07
        write(0xB0 &+ c.index, fbAlg)
        write(0xB4 &+ c.index, c.pan)

        let carriers = Play5.carrierMask[Int(c.algorithm)]
        for op in 0..<4 {
            let slot = opOrder[op] & 3
            let offset = UInt8(slot * 4) &+ c.index
            write(0x30 &+ offset, fmVoices[base + layout.dtMulOffset + op])
            let rawTL = fmVoices[base + layout.tlOffset + op] & 0x7F
            c.baseTL[slot] = rawTL
            if (carriers >> slot) & 1 == 0 {
                write(0x40 &+ offset, rawTL)
            }
            write(0x50 &+ offset, fmVoices[base + layout.ksArOffset + op])
            write(0x60 &+ offset, fmVoices[base + layout.amDrOffset + op])
            write(0x70 &+ offset, fmVoices[base + layout.srOffset + op])
            write(0x80 &+ offset, fmVoices[base + layout.slRrOffset + op])
        }
        writeFMTotalLevel(c)
        channels[channel] = c
    }

    mutating func setLevel(_ channel: Int, _ level: Int) {
        guard channels.indices.contains(channel) else { return }
        var c = channels[channel]
        c.level = level
        if c.isSSG {
            if c.soundingKey != nil { writeSSGAmplitude(c) }
        } else if c.voice >= 0 {
            writeFMTotalLevel(c)
        }
        channels[channel] = c
    }

    mutating func setDetune(_ channel: Int, _ detune: Int16) {
        guard channels.indices.contains(channel) else { return }
        var c = channels[channel]
        c.detune = detune
        if let key = c.soundingKey {
            if c.isSSG { writeSSGPeriod(c, key: key) } else { writeFMFrequency(c, key: key) }
        }
        channels[channel] = c
    }

    mutating func setVibrato(_ channel: Int, mode: UInt8) {
        guard channels.indices.contains(channel) else { return }
        var c = channels[channel]
        let changed = c.vibratoMode != mode
        c.vibratoMode = mode
        if mode == 0 { c.vibratoPhase = 0 }
        if changed, let key = c.soundingKey {
            if c.isSSG { writeSSGPeriod(c, key: key) } else { writeFMFrequency(c, key: key) }
        }
        channels[channel] = c
    }

    // F8 uses bit 1 for left and bit 0 for right. YM2203 mixes to mono.
    mutating func setPan(_ channel: Int, bits: UInt8) {
        guard channels.indices.contains(channel), !channels[channel].isSSG else { return }
        channels[channel].pan = (bits & 3) << 6
        write(0xB4 &+ channels[channel].index, channels[channel].pan)
    }

    mutating func setMixer(_ channel: Int, bits: UInt8) {
        guard channels.indices.contains(channel), channels[channel].isSSG else { return }
        let shift = channels[channel].index
        channels[channel].mixerConfigured = true
        mixer = (mixer & ~(9 << shift)) | ((bits & 9) << shift)
        write(7, mixer)
    }

    func setNoisePeriod(_ period: UInt8) {
        write(6, period & 31)
    }

    mutating func setSSGEnvelopeOff(_ channel: Int, _ off: Bool) {
        guard channels.indices.contains(channel), channels[channel].isSSG else { return }
        channels[channel].ssgEnvelopeOff = off
    }

    mutating func noteOn(_ channel: Int, key: UInt8, velocity: UInt8, legato: Bool) {
        guard channels.indices.contains(channel) else { return }
        var c = channels[channel]
        if !legato { c.vibratoPhase = 0 }
        c.soundingKey = key
        if c.isSSG {
            // Enable tone bit for this SSG channel (bit clear = enabled), keep noise disabled.
            let toneBit: UInt8 = 1 << c.index
            let noiseBit: UInt8 = 1 << (c.index + 3)
            let nextMixer = (mixer & ~toneBit) | noiseBit
            if !c.mixerConfigured && nextMixer != mixer {
                mixer = nextMixer
                write(0x07, mixer)
            }
            writeSSGPeriod(c, key: key)
            writeSSGAmplitude(c)
        } else {
            if !legato {
                // Ensure clean key-on edge if a previous note wasn't keyed off.
                write(0x28, c.index)
            }
            writeFMFrequency(c, key: key)
            writeFMTotalLevel(c)
            if !legato {
                write(0x28, 0xF0 | c.index)
            }
        }
        channels[channel] = c
    }

    mutating func noteOff(_ channel: Int, key: UInt8) {
        guard channels.indices.contains(channel), channels[channel].soundingKey == key else {
            return
        }
        var c = channels[channel]
        c.soundingKey = nil
        if c.isSSG {
            write(0x08 &+ c.index, 0)
        } else {
            write(0x28, c.index)
        }
        channels[channel] = c
    }

    mutating func allNotesOff() {
        for index in channels.indices {
            if let key = channels[index].soundingKey {
                noteOff(index, key: key)
            }
        }
    }

    mutating func allSoundOff() {
        for index in channels.indices {
            let c = channels[index]
            if c.isSSG {
                write(0x08 &+ c.index, 0)
            } else {
                write(0x28, c.index)
                for slot in 0..<4 {
                    write(0x40 &+ UInt8(slot * 4) &+ c.index, 0x7F)
                }
            }
        }
        write(0x07, 0x3F)
        silence()
    }

    // MARK: - Vibrato LFO (approximate, uncalibrated)

    mutating func advanceVibrato(deltaSeconds: Double) {
        guard deltaSeconds > 0 else { return }
        let phaseInc = deltaSeconds * calibration.vibratoRateHz
        for index in channels.indices {
            var c = channels[index]
            guard let key = c.soundingKey, c.vibratoMode > 0 else { continue }
            c.vibratoPhase += phaseInc
            if c.vibratoPhase >= 1.0 { c.vibratoPhase -= floor(c.vibratoPhase) }
            if c.isSSG { writeSSGPeriod(c, key: key) } else { writeFMFrequency(c, key: key) }
            channels[index] = c
        }
    }

    // MARK: - Pitch & Register Helpers

    func frequencyHz(for c: Channel, key: UInt8) -> Double {
        let semitoneCents = Double(Int(key) - calibration.a4MidiNote) * 100.0
        let detuneCents = Double(c.detune) * calibration.detuneCentsPerUnit
        let vibDepth: Double =
            switch c.vibratoMode {
            case 1: calibration.vibratoDepthCentsMode1
            case 2: calibration.vibratoDepthCentsMode2
            default: 0.0
            }
        let vibCents = vibDepth > 0 ? sin(2.0 * Double.pi * c.vibratoPhase) * vibDepth : 0.0
        return calibration.a4Hz * pow(2.0, (semitoneCents + detuneCents + vibCents) / 1200.0)
    }

    /// Standard YM2203 OPN F-number and block:
    /// `f = fnum * 2^(block - 1) * masterClock / (prescale(6) * ops(12) * 2^20)`.
    func fmBlockAndFnum(frequencyHz: Double) -> (block: UInt8, fnum: UInt16) {
        guard frequencyHz > 0 else { return (0, 0) }
        var block = 0
        // At block 0, exponent is 2^(-1), so fnum_0 = freq * 72 * 2^21 / masterClock.
        var scaled = frequencyHz * 72.0 * 2_097_152.0 / calibration.masterClock
        while scaled >= 2048.0 && block < 7 {
            scaled *= 0.5
            block += 1
        }
        let fnum = UInt16(max(0, min(2047, Int(scaled.rounded()))))
        return (UInt8(block), fnum)
    }

    /// YM2203 SSG 12-bit period: `period = masterClock / (ssgClockDivisor * freq)`.
    func ssgPeriod(frequencyHz: Double) -> UInt16 {
        guard frequencyHz > 0 else { return 0x0FFF }
        let raw = (calibration.masterClock / (calibration.ssgClockDivisor * frequencyHz)).rounded()
        return UInt16(max(1, min(0x0FFF, Int(raw))))
    }

    // MUSIC.BIN 1A6C, 1A80, 1AB0. Pitch offsets are register units.
    private static let levels: [UInt8] = [54,51,48,45,42,40,37,34,32,29,26,24,21,18,16,13,10,8,5,2]
    private static let fmPitch = [618,655,694,735,779,825,874,926,981,1040,1102,1167]
    private static let periods = [3816,3602,3400,3209,3029,2859,2698,2547,2404,2269,2142,2022]

    private func writeFMFrequency(_ c: Channel, key: UInt8) {
        let n = Int(key)
        let pitch = ((n / 12) << 11) + Self.fmPitch[n % 12] + Int(c.detune)
        let block = UInt8((pitch >> 11) & 7)
        let fnum = pitch & 2047
        write(0xA4 &+ c.index, (block << 3) | UInt8((fnum >> 8) & 0x07))
        write(0xA0 &+ c.index, UInt8(fnum & 0xFF))
    }

    private func writeFMTotalLevel(_ c: Channel) {
        let carriers = Play5.carrierMask[Int(c.algorithm)]
        let tl = Self.levels[min(19, max(0, c.level))]
        for slot in 0..<4 where (carriers >> slot) & 1 == 1 {
            write(0x40 &+ UInt8(slot * 4) &+ c.index, tl)
        }
    }

    private func writeSSGPeriod(_ c: Channel, key: UInt8) {
        let n = Int(key)
        let raw = UInt16(truncatingIfNeeded: Self.periods[n % 12] + Int(c.detune)) >> (n / 12)
        let period = raw & 0x8000 != 0 ? 0 : min(raw, 4095)
        write(c.index &* 2, UInt8(period & 0xFF))
        write(c.index &* 2 &+ 1, UInt8((period >> 8) & 0x0F))
    }

    private func writeSSGAmplitude(_ c: Channel) {
        let amp = UInt8(max(0, min(calibration.ssgMaxLevel, c.level)))
        write(0x08 &+ c.index, amp)
    }

    private func write(_ address: UInt8, _ data: UInt8) {
        if let sink { sink(address, data) } else if let chip { cym2203_write(chip, address, data) }
    }
}
