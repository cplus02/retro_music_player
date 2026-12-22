// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Adapted for Swift from spessasus/spessasynth_core 4a6935c3, gs/implementation/dsp:
// modulated_delay, stereo_chorus_flanger, step_flanger, space_d, hexa_chorus,
// tremolo_chorus and conversion. The six programs reuse fixed tap and line storage.

import Foundation

final class GSInsertModulation {
    private enum Program: UInt16 {
        case flanger = 0x0123, stepFlanger = 0x0124, hexa = 0x0140, tremolo = 0x0141
        case chorus = 0x0142, spaceD = 0x0143
    }

    private static let lineGain = 127.0 / 128
    private var program = Program.flanger
    private var p = SIMD32<UInt8>.zero
    private var rate = 48_000.0, step = 1.5
    private var phase = 0.0, increment = 0.0, offset = 0.0
    private var feedback = 0.0, smoothing = 0.0
    private var clock = 0.0, stepIncrement = 0.0, held = 0.0
    private var smoothed = SIMD2<Double>.zero
    private var tremolo = 0.0, tremIncrement = 0.0, depth = 0.0, rest = 0.0
    private var pans = SIMD8<Double>.zero
    private var leftLine = GSGridLine(), rightLine = GSGridLine(), mono = GSGridLine()
    private var taps = InlineArray<12, GSFadedGrid>(repeating: GSFadedGrid())
    private var lag = GSOutputLag(), dcL = GSFirstOrder(), dcR = GSFirstOrder()
    private var toneL = GSFirstOrder(), toneR = GSFirstOrder()
    private var output = GSStereoOutput()

    func configure(sampleRate: Double) {
        precondition(sampleRate.isFinite && sampleRate > 0)
        rate = sampleRate
        step = rate / 32_000
        smoothing = 1 - pow(8112.0 / 8192, 1 / step)
        // 100 ms pre-delay + 12.5 ms swing, plus Hexa's five 20 ms deviations.
        leftLine.configure(rate: rate, seconds: 0.114)
        rightLine.configure(rate: rate, seconds: 0.114)
        mono.configure(rate: rate, seconds: 0.213)
        lag = GSOutputLag(delay: step)
        let dc = tan(.pi * min(19.88, rate * 0.49) / rate)
        dcL.highPass(dc); dcR.highPass(dc)
        output.configure(sampleRate: rate)
        setType(program.rawValue)
    }

    func reset() {
        phase = 0; clock = 0; held = 0; tremolo = 0; smoothed = .zero
        leftLine.frame = 0; rightLine.frame = 0; mono.frame = 0
        lag.clear(); dcL.clear(); dcR.clear(); toneL.clear(); toneR.clear(); output.clear()
        update()
    }

    func setType(_ type: UInt16) {
        guard let selected = Program(rawValue: type) else { return }
        program = selected
        p = .zero
        p[15] = 64; p[16] = 64; p[17] = 64
        let patch: SIMD8<UInt8> = switch selected {
        // First seven parameters and output level.
        case .flanger:     SIMD8(0, 0, 16, 11, 24, 104, 90, 104)
        case .chorus:      SIMD8(0, 0, 10, 8, 111, 0, 90, 104)
        case .stepFlanger: SIMD8(10, 5, 95, 79, 90, 54, 0, 96)
        case .spaceD:      SIMD8(32, 8, 127, 90, 0, 0, 0, 96)
        case .hexa:        SIMD8(24, 8, 127, 5, 66, 16, 0, 112)
        case .tremolo:     SIMD8(16, 8, 40, 40, 60, 96, 0, 127)
        }
        for i in 0..<7 { p[i] = patch[i] }
        p[19] = patch[7]
        if selected == .tremolo { p[15] = 127 }
        reset()
    }

    func setParameter(_ index: Int, value: UInt8) {
        guard (0..<20).contains(index), value <= 127, p[index] != value else { return }
        if index == 0 && (program == .chorus || program == .flanger) && value > 2 { return }
        if program == .hexa {
            if (index == 3 || index == 5) && value > 20 { return }
            if index == 4 && !(44...84).contains(value) { return }
        }
        p[index] = value
        update()
    }

    private func update() {
        // Delays and swings are expressed in 32 kHz samples, not host frames.
        func swing(_ value: Int) -> Double { 25_395 * (exp(0.00546 * Double(value)) - 1) / 64 }
        let stereo = program == .chorus || program == .flanger
        let base = stereo ? 2 : 0
        let pre = GSInsertGain.preDelay(Int(p[base])) * 32
        let width = swing(Int(p[base + 2]))
        increment = 2 * GSInsertGain.rate1(Int(p[base + 1])) / rate
        let phaseIndex = stereo ? 6 : (program == .stepFlanger ? 4 : 3)
        offset = Double(min(90, p[phaseIndex])) / 90
        let frame = max(mono.frame, leftLine.frame)
        func place(_ tap: Int, _ delay: Double, _ depth: Double) {
            taps[tap].set(base: delay, depth: depth, empty: frame == 0, frame: frame)
        }
        switch program {
        case .flanger, .chorus, .stepFlanger:
            setTone(stereo: stereo)
            stepIncrement = 2 * GSInsertGain.rate1(Int(p[5])) / rate
            feedback = program == .chorus ? 0 : GSInsertGain.feedbackGain(Int(p[base + 3]))
            place(0, pre, width); place(1, pre, width)
            // Feedback taps are one grid point later, read before writing this frame.
            place(2, pre + 1, width); place(3, pre + 1, width)
        case .spaceD:
            // The right line lags by 16 ticks. Each channel difference needs its own pair.
            place(0, pre, width / 4); place(1, pre + 15, width / 4)
            place(2, pre + 1, width / 4); place(3, pre + 16, width / 4)
        case .hexa:
            let spread = SIMD8<Double>(3, 2, 1, -1, -2, -3, 0, 0)
            for i in 0..<6 {
                let delay = pre + Double(i * Int(p[3]) * 32)
                let deviation = i * (Int(p[4]) - 64)
                let w = swing(max(0, min(127, Int(p[2]) + deviation)))
                place(i, delay - 1, w); place(i + 6, delay, w)
                pans[i] = Double(p[5]) * spread[i] * (136.0 / 32_768)
            }
        case .tremolo:
            place(0, pre - 1, width); place(1, pre, width)
            place(2, 0, width); place(3, 0, width)
            tremIncrement = 2 * GSInsertGain.rate1(Int(p[4])) / rate
            depth = GSInsertGain.levelGain(Int(p[5]))
            rest = floor((127 - 128 * depth) / 2) / 64
        }
        output.set(balance: Int(p[15]), low: Int(p[16]), high: Int(p[17]),
                   gain: GSInsertGain.levelGain(Int(p[19])) * GSInsertGain.stageGain)
    }

    private func setTone(stereo: Bool) {
        guard stereo && p[0] != 0 else {
            let gain = stereo ? Self.lineGain * Self.lineGain : 1
            toneL.set(gain, 0, 0); toneR.set(gain, 0, 0)
            return
        }
        // Preserve the 32 kHz hardware's byte rounding of both gain and pole.
        let cut = SIMD16<Double>(250, 315, 400, 500, 630, 800, 1000, 1250,
                                 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000)
        let k = tan(.pi * cut[Int(p[1]) / 8] / 32_000)
        let c = (1 - k) / (1 + k)
        let pole = (128 * c).rounded()
        let corner = atan((128 - pole) / (128 + pole)) * 32_000 / .pi
        let t = tan(.pi * min(corner, rate * 0.49) / rate)
        let sign = p[0] == 2 ? -1.0 : 1.0
        let gain = Self.lineGain * 2 * (64 * (1 - sign * c)).rounded() / (128 - sign * pole)
        let b = (p[0] == 2 ? gain : gain * t) / (1 + t)
        let a = (1 - t) / (1 + t)
        toneL.set(b, sign * b, a); toneR.set(b, sign * b, a)
    }

    private func triangle(_ phase: Double) -> Double { abs(phase >= 1 ? phase - 2 : phase) }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        phase += increment
        if phase >= 1 { phase -= 2 }
        let l = Double(left), r = Double(right)
        let wet: (Double, Double)
        switch program {
        case .hexa, .tremolo:
            mono.write(dcL.process(0.5 * (lag.process(l) + r) * Self.lineGain))
            wet = program == .hexa ? hexa() : tremoloChorus(l, r)
        case .spaceD:
            leftLine.write(dcL.process(l * Self.lineGain))
            rightLine.write(dcR.process(r * Self.lineGain))
            let a = abs(phase), b = triangle(phase + offset)
            let ll = taps[0].read(leftLine, position: a, step: step, bandLimited: true)
            let rl = taps[1].read(rightLine, position: b, step: step, bandLimited: true)
            let lr = taps[2].read(leftLine, position: a, step: step, bandLimited: true)
            let rr = taps[3].read(rightLine, position: b, step: step, bandLimited: true)
            wet = (ll - rl, rr - lr)
        default:
            wet = stereo(l * Self.lineGain, r * Self.lineGain)
        }
        let result = output.process(l, wet.0, r, wet.1)
        return (Float(result.left), Float(result.right))
    }

    private func stereo(_ left: Double, _ right: Double) -> (Double, Double) {
        let stepped = program == .stepFlanger
        if stepped {
            clock += stepIncrement
            if clock >= 0 { held = phase; clock = -1 }
        }
        let p = stepped ? held : phase
        let target = SIMD2(abs(p), triangle(p + offset))
        smoothed += (stepped ? smoothing : 1) * (target - smoothed)
        let pos = program == .chorus ? smoothed : smoothed * smoothed
        var l = left, r = right
        if feedback != 0 {
            l += feedback * taps[2].read(leftLine, position: pos.x, step: step, offset: 1, bandLimited: true)
            r += feedback * taps[3].read(rightLine, position: pos.y, step: step, offset: 1, bandLimited: true)
        }
        leftLine.write(toneL.process(dcL.process(l)))
        rightLine.write(toneR.process(dcR.process(r)))
        return (taps[0].read(leftLine, position: pos.x, step: step),
                taps[1].read(rightLine, position: pos.y, step: step))
    }

    private func hexa() -> (Double, Double) {
        var l = 0.0, r = 0.0
        for i in 0..<6 {
            let pos = triangle(phase + Double(i) / 3)
            l += (0.25 + pans[i]) * taps[i].read(mono, position: pos, step: step)
            r += (0.25 - pans[i]) * taps[i + 6].read(mono, position: pos, step: step)
        }
        return (l, r)
    }

    private func tremoloChorus(_ l: Double, _ r: Double) -> (Double, Double) {
        let a = taps[0].read(mono, position: abs(phase), step: step)
        let b = taps[1].read(mono, position: triangle(phase + 1), step: step)
        // Bypassed DC blockers still flush values below the reference's silence threshold.
        let x = 0.25 * (a + l), y = 0.25 * (b + r)
        leftLine.write(abs(x) < 1e-30 ? 0 : x); rightLine.write(abs(y) < 1e-30 ? 0 : y)
        let c = taps[2].read(leftLine, position: triangle(phase + 0.5), step: step)
        let d = taps[3].read(rightLine, position: triangle(phase + 1.5), step: step)
        tremolo += tremIncrement
        if tremolo >= 1 { tremolo -= 2 }
        return ((depth * abs(tremolo) + rest) * (2 * a + c),
                (depth * triangle(tremolo + offset) + rest) * (2 * b + d))
    }
}
