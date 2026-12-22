// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Swift adaptation of SpessaSynth Core 4a6935c3 humanizer.ts and formant_filter.ts.
import Foundation

/// 01 03: Two alternating formant banks. The B bank has inverted polarity.
final class GSInsertHumanizer {
    private struct Bank {
        private static let vowels: InlineArray<5, SIMD8<Double>> = [
            SIMD8(0x19A2,0x0F80,0x1800,0x3F80,0x0B52,0x1300,0x0900,0x1800),
            SIMD8(0x073C,0x1C00,0x1800,0x2000,0x1490,0x1B00,0x0F80,0x1E80),
            SIMD8(0x03F2,0x1000,0x3000,0x02D0,0x05C0,0x0700,0x2000,0x3000),
            SIMD8(0x0DCF,0x1E00,0x1800,0x2000,0x0EBE,0x1700,0x1600,0x2180),
            SIMD8(0x0DCF,0x1580,0x2A80,0x1E00,0x0349,0x0980,0x1600,0x1A80)
        ]
        var first = GSSection(), second = GSSection(), average = GSFirstOrder()

        mutating func load(_ index: Int, rate: Double) {
            func prototype(_ f: Double, _ q: Double) -> (Double, Double) {
                let s = 4 - 2 * f * q - f * f
                let w = f / sqrt(s)
                let hz = min(32_000 / .pi * atan(w), rate * 0.49)
                return (s, rate == 32_000 ? 1 : w / tan(.pi * hz / rate))
            }
            let v = Self.vowels[index] / SIMD8(32768,32768,8192,8192,8192,32768,8192,8192)
            let (s, l) = prototype(v[0], v[1])
            let k = 1.25 * v[1] * v[0]
            first.analog(0, k * (2 * v[3] - v[2] * v[0]) * l, k * v[2] * v[0],
                         s * l * l, 2 * v[0] * v[1] * l, v[0] * v[0])
            let (t, m) = prototype(v[4], v[5])
            let h = 2.5 * v[5]
            second.analog(h * (2 * v[6] + v[4] * v[7]) * m * m, h * v[4] * v[7] * m, 0,
                          t * m * m, 2 * v[4] * v[5] * m, v[4] * v[4])
            average.lowPass(tan(.pi * min(8000, rate * 0.49) / rate))
        }

        mutating func process(_ x: Double) -> Double {
            first.process(x) + average.process(second.process(x))
        }
    }

    private let drive = GSDrive()
    private var input = GSOutputLag(), output = GSOutputLag()
    private var low = GSFirstOrder(), high = GSFirstOrder()
    private var rate = 48_000.0, fade = 0.0, target = 0.0, speed = 0.0
    private var a = Bank(), b = Bank(), vowel = 0
    private var pan = 64, level = 127, enabled = true
    private var leftGain = 0.0, rightGain = 0.0

    func configure(sampleRate: Double) {
        rate = sampleRate
        input = GSOutputLag(delay: rate / 32_000)
        output = GSOutputLag(delay: rate / 32_000)
        drive.configure(sampleRate: rate)
        drive.setPreset(.humanizer)
        setType(0x0103)
    }

    func reset() {
        drive.reset(); input.clear(); output.clear(); low.clear(); high.clear()
        a = Bank(); b = Bank()
        a.load(0, rate: rate); b.load(vowel == 0 ? 1 : vowel, rate: rate)
        target = vowel == 0 ? 0 : -1
        fade = 0
    }

    func setType(_ type: UInt16) {
        vowel = 0; enabled = true; pan = 64; level = 127
        drive.setDrive(48)
        setParameter(3, value: 127)
        setParameter(16, value: 64); setParameter(17, value: 64)
        updatePan()
        reset()
    }

    func setParameter(_ index: Int, value: UInt8) {
        guard value < 128 else { return }
        let v = Int(value)
        let db = Double(min(12, max(-12, v - 64)))
        switch index {
        case 0: drive.setDrive(v)
        case 1 where v < 2: enabled = v == 1
        case 2 where v < 5 && v != vowel:
            vowel = v
            if target == 0 { b.load(v, rate: rate); target = -1 }
            else { a.load(v, rate: rate); target = 0 }
        case 3:
            let words: InlineArray<16, Double> = [1,2,3,4,5,6,7,8,9,10,12,16,32,64,128,255]
            speed = 1 - pow(1 - 1 / (32_000 * (8.192 / words[v >> 3])), 32_000 / rate)
        case 16: low.lowShelf(tan(.pi * min(224.5, rate * 0.49) / rate), dB: db)
        case 17: high.highShelf(tan(.pi * min(3969, rate * 0.49) / rate), dB: db)
        case 18: pan = v; updatePan()
        case 19: level = v; updatePan()
        default: break
        }
    }

    private func updatePan() {
        let gain = GSInsertGain.levelGain(level) * (GSInsertGain.stageGain / (127.0 / 256)) * 127 / 128
        leftGain = GSInsertGain.panLeft(pan) * gain
        rightGain = GSInsertGain.panRight(pan) * gain
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        let mono = 0.5 * (input.process(Double(left)) + Double(right))
        let driven = drive.processDrive(mono * (127.0 / 256 * 127 / 128))
        let x = enabled ? driven : drive.blockedInput
        fade += speed * (target - fade)
        let y = (1 + fade) * a.process(x) + fade * b.process(x)
        let z = high.process(low.process(y))
        return (Float(z * leftGain), Float(output.process(z * rightGain)))
    }
}
