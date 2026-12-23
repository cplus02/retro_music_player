// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import MidiCompat

/// Yamaha MU1000/2000 Data List, pp. 58, 62, 64–65, 77, 99–100 (02 01 xx).
/// Translate XG controls to the existing wet-only tanks and modulated delay;
/// these approximate the programs, not the Yamaha DSP or its exact decay times.
final class XGSystemFX {
    private let tank = GSInsertReverb()
    private let modulation = GSInsertModulation()
    private var high = GSFirstOrder(), low = GSFirstOrder()
    private var rate = 48_000.0
    private var reverbID = -1, chorusID = -1
    private var reverbGain = SIMD2<Float>.zero, chorusGain = SIMD2<Float>.zero
    private var cross: Float = 0
    private var stereo = false
    var replaceReverb: Bool { reverbID >= 0 }
    var replaceChorus: Bool { chorusID >= 0 }

    func configure(sampleRate: Double) {
        rate = sampleRate
        tank.configure(sampleRate: sampleRate)
        modulation.configure(sampleRate: sampleRate)
        reset()
    }

    func reset() {
        tank.reset(); modulation.reset()
        high.clear(); low.clear()
        reverbID = -1; chorusID = -1; cross = 0
    }

    // Preset controls cross-checked against SpessaSynth Core XG reverbs/choruses.
    // Tank character, reverb time, initial delay, HPF, LPF, high damp.
    private func room(_ id: Int) -> (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)? {
        switch id {
        case 0x0100, 0x0106: (4, 18, 8, 13, 49, 8)
        case 0x0101: (4, 25, 28, 6, 46, 7)
        case 0x0107: (4, 18, 28, 6, 46, 7)
        case 0x0200: (0, 5, 16, 4, 49, 8)
        case 0x0201: (0, 12, 5, 4, 38, 8)
        case 0x0202: (0, 9, 47, 5, 36, 8)
        case 0x0205: (0, 11, 5, 4, 38, 8)
        case 0x0206: (0, 13, 16, 4, 49, 8)
        case 0x0207: (0, 15, 47, 5, 36, 8)
        case 0x0300: (2, 19, 16, 7, 54, 6)
        case 0x0301: (2, 11, 16, 7, 51, 6)
        case 0x0400: (3, 25, 6, 8, 49, 5)
        case 0x0407: (3, 13, 6, 8, 49, 5)
        case 0x1000: (1, 9, 11, 0, 46, 7)
        case 0x1100: (2, 48, 19, 0, 44, 7)
        case 0x1200: (5, 59, 63, 0, 45, 4)
        case 0x1300: (0, 3, 3, 0, 34, 8)
        default: nil
        }
    }

    // Frequency, depth, signed feedback (64 = none), delay offset.
    private func motion(_ id: Int) -> SIMD4<UInt8>? {
        switch id {
        case 0x4100: SIMD4(6, 54, 77, 106)
        case 0x4101: SIMD4(8, 63, 64, 30)
        case 0x4102: SIMD4(4, 44, 64, 110)
        case 0x4103: SIMD4(9, 10, 64, 109)
        case 0x4104: SIMD4(26, 34, 67, 105)
        case 0x4105: SIMD4(9, 34, 69, 105)
        case 0x4106: SIMD4(26, 29, 75, 102)
        case 0x4107: SIMD4(6, 43, 107, 111)
        case 0x4108: SIMD4(9, 32, 69, 104)
        case 0x4200: SIMD4(12, 32, 64, 0)
        case 0x4201: SIMD4(28, 18, 90, 2)
        case 0x4202: SIMD4(4, 63, 44, 2)
        case 0x4208: SIMD4(8, 29, 64, 0)
        case 0x4300: SIMD4(14, 14, 104, 2)
        case 0x4301: SIMD4(32, 17, 26, 2)
        case 0x4307: SIMD4(3, 21, 120, 1)
        case 0x4308: SIMD4(4, 109, 109, 2)
        default: nil
        }
    }

    // Inverse GSInsertGain.preDelay, rounded to the nearest supported step.
    private func delay(_ ms: Double) -> UInt8 {
        if ms <= 5 { return UInt8((ms * 10).rounded()) }
        if ms <= 10 { return UInt8((40 + ms * 2).rounded()) }
        if ms <= 50 { return UInt8((50 + ms).rounded()) }
        return UInt8((75 + ms / 2).rounded())
    }

    private func frequency(_ code: UInt8) -> UInt8 {
        // Table #1, quantized to GS rate1's 0.05 ... 10 Hz range.
        let n = Double(code)
        let hz: Double = switch code {
        case ...64: n * 0.04207
        case ...76: 2.69 + (n - 64) * 0.08414
        case ...88: 3.70 + (n - 76) * 0.16828
        default: min(10, 5.72 + (n - 88) * 0.33656)
        }
        if hz <= 5 { return UInt8(max(0, (20 * hz).rounded() - 1)) }
        if hz <= 7 { return UInt8((10 * hz).rounded() + 49) }
        return UInt8((2 * hz).rounded() + 105)
    }

    func update(_ p: XGEffectParameters) {
        func value(_ address: Int, _ fallback: UInt8, _ range: ClosedRange<UInt8> = 0...127) -> UInt8 {
            range.contains(p[address]) ? p[address] : fallback
        }
        func gain(_ address: Int) -> SIMD2<Float> {
            let pan = Float(value(address + 1, 64, 1...127)) - 64
            return SIMD2(min(1, 1 - pan / 63), min(1, 1 + pan / 63)) * (Float(value(address, 64)) / 64)
        }
        func type(_ base: Int, _ initial: Int) -> Int {
            guard p[base] < 128, p[base + 1] < 128 else { return initial }
            return Int(p[base]) << 8 | Int(p[base + 1])
        }
        let system = p[0x5A] == 1
        let c = type(0x20, 0x4100), r = type(0, 0x0100)
        let patch = motion(c), space = room(r)
        cross = patch == nil || space == nil ? 0 : Float(value(0x2E, 0)) / 64
        let useC = cross > 0 || (system && value(0x59, 0) > 0) || (p[0x20] < 128 && p[0x21] < 128)
            || p[0x2C] < 128 || (1...127).contains(p[0x2D]) || p[0x22] < 128 || p[0x23] < 128
            || (1...127).contains(p[0x24]) || p[0x25] < 128 || (52...76).contains(p[0x28])
            || (52...76).contains(p[0x2A]) || p[0x34] <= 1
        let useR = cross > 0 || (system && value(0x58, 0) > 0) || (p[0] < 128 && p[1] < 128)
            || p[0x0C] < 128 || (1...127).contains(p[0x0D]) || p[2] <= 69 || p[4] <= 63
            || p[5] <= 52 || (34...60).contains(p[6]) || (1...10).contains(p[0x13])
        // -1: native. A complete unknown type, like NO EFFECT, silences only its bus.
        let nextC = useC ? (patch == nil ? 0 : c) : -1
        let nextR = useR ? (space == nil ? 0 : r) : -1
        if nextC != chorusID {
            chorusID = nextC
            modulation.setType(0x0123) // Stereo modulated delay with bipolar feedback.
            modulation.setParameter(15, value: 127)
            modulation.setParameter(19, value: 127)
        }
        if nextR != reverbID {
            reverbID = nextR
            high.clear(); low.clear()
            tank.setType(0x0155)
            tank.setParameter(15, value: 127)
        }
        chorusGain = gain(0x2C); reverbGain = gain(0x0C)
        if chorusID > 0, let patch {
            let flanger = c >> 8 == 0x43
            stereo = flanger || value(0x34, c & 255 == 8 ? 1 : 0, 0...1) == 1
            let offset = Double(value(0x25, patch.w))
            let ms = offset <= 100 ? offset / 10 : offset <= 105 ? 10 + (offset - 100) * 1.1 : (offset - 95) * 1.5625
            modulation.setParameter(2, value: delay(ms))
            modulation.setParameter(3, value: frequency(value(0x22, patch.x)))
            modulation.setParameter(4, value: value(0x23, patch.y))
            let feedback = Int(value(0x24, patch.z, 1...127)) - 64
            modulation.setParameter(5, value: UInt8(64 + feedback * 49 / 63))
            let phase = flanger ? abs(Int(value(0x33, 4, 4...124)) - 64) * 3 / 2 : 90
            modulation.setParameter(6, value: UInt8(phase))
            modulation.setParameter(16, value: value(0x28, 64, 52...76))
            modulation.setParameter(17, value: value(0x2A, 64, 52...76))
        }
        if reverbID > 0, let (character, time, initial, hpf, lpf, damp) = space {
            tank.setParameter(0, value: character)
            let pre = Double(value(4, initial, 0...63)) * 1.574 + 0.1 // Table #5
            tank.setParameter(1, value: delay(pre))
            // Compress the 70 Table #4 time steps into the tank's stable feedback range.
            tank.setParameter(2, value: UInt8(127 - 1000 / (10 + Int(value(2, time, 0...69)))))
            tank.setParameter(3, value: value(0x13, damp, 1...10) * 12)
            func cutoff(_ code: UInt8) -> Double {
                let hz = 1000 * exp2((Double(code) - 34) / 6) // Table #3, sixth octaves
                return tan(.pi * min(0.49, hz / rate))
            }
            let h = value(5, hpf, 0...52), l = value(6, lpf, 34...60)
            if h == 0 { high.bypass() } else { high.highPass(cutoff(h)) }
            if l == 60 { low.bypass() } else { low.lowPass(cutoff(l)) }
        }
    }

    func process(reverb: SIMD2<Float>, chorus: SIMD2<Float>) -> SIMD2<Float> {
        var wet = SIMD2<Float>.zero
        if chorusID > 0 {
            let input = stereo ? chorus : SIMD2(repeating: (chorus.x + chorus.y) * 0.5)
            let taps = modulation.process(left: input.x, right: input.y)
            wet = SIMD2(taps.left, taps.right)
        }
        var result = wet * chorusGain
        if reverbID > 0 {
            // Cross-send taps the effect, independently of its main return and pan.
            let send = reverb + wet * cross
            let input = Float(low.process(high.process(Double(send.x + send.y) * 0.5)))
            let tail = tank.process(left: input, right: input)
            result += SIMD2(tail.left, tail.right) * reverbGain
        }
        return result
    }
}
