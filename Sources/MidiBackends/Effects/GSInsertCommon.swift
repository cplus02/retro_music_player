// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Swift adaptation of SpessaSynth Core 4a6935c3 conversion.ts, stereo_output.ts
// and faded_read.ts. Fixed storage; changes queue behind a 10 ms tap fade.
import Foundation

extension GSInsertGain {
    static func preDelay(_ code: Int) -> Double {
        let ticks: Int = switch code {
        case 0...50: code * 16 / 5
        case 51...60: 160 + (code - 50) * 16
        case 61...100: 320 + (code - 60) * 32
        default: min(3200, 1600 + (code - 100) * 64)
        }
        return Double(ticks) / 32
    }

    static func rate1(_ code: Int) -> Double {
        let hz: Double = switch code {
        case 0..<100: Double(code + 1) / 20
        case 100..<120: Double(code - 49) / 10
        default: min(10, Double(code - 105) / 2)
        }
        return floor(hz * 8_388_608 / 16_000) * 16_000 / 8_388_608
    }

    static func feedbackGain(_ code: Int) -> Double {
        Double(min(98, max(-98, (code - 64) * 2)) * 127 / 100) / 128
    }
}

extension GSInsertGain {
    // Dly3: whole hardware ticks, with a minimum of one even at code 0.
    static func delay3Ticks(_ code: Int) -> Double {
        switch code {
        case ...90: max(1, GSInsertGain.preDelay(code) * 32)
        case 91...116: Double((40 + (code - 90) * 10) * 32)
        default: Double(min(500, 300 + (code - 116) * 20) * 32)
        }
    }

    static func rate2(_ code: Int) -> Double {
        floor(Double(code + 1) / 20 * 8_388_608 / 16_000) * 16_000 / 8_388_608
    }

    static func modulationDepth(_ code: Int) -> Double {
        25_395 * (exp(0.00546 * Double(code)) - 1) / 2048
    }

    static func resonanceGain(_ code: Int) -> Double {
        let words: InlineArray<128, UInt8> = [
            0,1,1,2,3,3,4,4,5,6,6,7,8,8,9,10,
            10,11,12,12,13,14,15,15,16,17,17,18,19,20,20,21,
            22,22,23,24,25,26,26,27,28,29,29,30,31,32,33,33,
            34,35,36,37,37,38,39,40,41,42,42,43,44,45,46,47,
            48,49,49,50,51,52,53,54,55,56,57,58,59,60,60,61,
            62,63,64,65,66,67,68,69,70,71,72,73,74,75,76,77,
            79,80,81,82,83,84,85,86,87,88,89,90,92,93,94,95,
            96,97,98,100,101,102,103,104,105,107,108,109,110,112,113,114
        ]
        return Double(words[code]) / 128
    }
}


extension GSFirstOrder {
    mutating func setDamp(_ value: Int, step: Double) {
        guard value < 120 else { bypass(); return }
        let hz = SIMD16<Double>(315,400,500,630,800,1000,1250,1600,2000,2500,3150,4000,5000,6300,8000,0)
        let k = 2 - cos(2 * .pi * hz[value >> 3] / 32_000)
        let pole = k - sqrt(k * k - 1)
        let gain = (1 - pole) / (1 + pole)
        let scale = 1 / step
        analog(gain, scale, gain * scale)
    }
}

struct GSFadedGrid {
    private var current = GSGrid(), previous = GSGrid()
    private var target = SIMD3<Double>.zero, active = SIMD3<Double>.zero, old = SIMD3<Double>.zero
    private var fade = 1.0, last = -1

    mutating func set(base: Double, depth: Double = 0, depth2: Double = 0, empty: Bool, frame: Int? = nil) {
        let next = SIMD3(base, depth, depth2)
        // Start measuring skipped frames at the edit, not at the last read:
        // a dormant feedback path may resume in the very same sample.
        if !empty && next != target && target == active && fade == 1 { last = frame ?? last }
        target = next
        if empty {
            active = target
            current = GSGrid()
            previous = GSGrid()
            fade = 1
            last = -1
        }
    }

    mutating func read(_ line: GSGridLine, position: Double = 0, position2: Double = 0,
                       step: Double, offset: Double = 0, bandLimited: Bool = false) -> Double {
        if line.frame - last > 1 || line.frame < last {
            active = target
            fade = 1
        } else if fade == 1 && active != target {
            swap(&current, &previous)
            old = active
            active = target
            fade = 0
        }
        last = line.frame
        let p = active.x + active.y * position + active.z * position2
        let y = current.read(line, position: p, step: step, offset: offset, bandLimited: bandLimited)
        guard fade < 1 else { return y }
        let q = old.x + old.y * position + old.z * position2
        let a = previous.read(line, position: q, step: step, offset: offset, bandLimited: bandLimited)
        let result = a + fade * (y - a)
        fade = min(1, fade + 1 / (320 * step))
        return result
    }
}

struct GSStereoOutput {
    private var lowL = GSFirstOrder(), lowR = GSFirstOrder(), highL = GSFirstOrder(), highR = GSFirstOrder()
    private var bass = 0.0, treble = 0.0, dry = 0.0, wet = 0.0, gain = 0.0

    mutating func configure(sampleRate: Double) {
        bass = tan(.pi * min(224.5, sampleRate * 0.49) / sampleRate)
        treble = tan(.pi * min(3969, sampleRate * 0.49) / sampleRate)
        clear()
    }

    mutating func clear() {
        lowL.clear(); lowR.clear(); highL.clear(); highR.clear()
    }

    mutating func set(balance: Int, low: Int, high: Int, gain: Double) {
        dry = GSInsertGain.balanceDry(balance)
        wet = GSInsertGain.balanceWet(balance)
        self.gain = gain
        let lo = Double(min(12, max(-12, low - 64)))
        let hi = Double(min(12, max(-12, high - 64)))
        lowL.lowShelf(bass, dB: lo); lowR.lowShelf(bass, dB: lo)
        highL.highShelf(treble, dB: hi); highR.highShelf(treble, dB: hi)
    }

    mutating func process(_ dryL: Double, _ wetL: Double, _ dryR: Double, _ wetR: Double) -> (left: Double, right: Double) {
        let l = lowL.process(dry * dryL + wet * wetL)
        let r = lowR.process(dry * dryR + wet * wetR)
        return (highL.process(l) * gain, highR.process(r) * gain)
    }
}
