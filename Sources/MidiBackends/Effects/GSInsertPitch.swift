// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Swift adaptation of spessasus/spessasynth_core 4a6935c3: pitch_shifter,
// pitch_shifter_effect, grid_read, fixed_read and the pitch conversion laws.
// Unlike the TypeScript version all taps share a fixed, preallocated ring.

import Foundation

/// GS 01 60 (two voices) and 01 61 (one voice with feedback).
final class GSInsertPitch {
    private struct Head {
        var first = GSFadedGrid(), second = GSFadedGrid()

        mutating func set(base: Double, width: Double, empty: Bool) {
            first.set(base: base, depth: width, empty: empty)
            second.set(base: base, depth: width, empty: empty)
        }

        mutating func read(_ line: GSGridLine, phase: Double, step: Double, offset: Double = 0) -> Double {
            let p = phase - floor(phase)
            let q = p < 0.5 ? p + 0.5 : p - 0.5
            let gain = 1 - abs(2 * p - 1)
            let a = first.read(line, position: p, step: step, offset: offset)
            let b = second.read(line, position: q, step: step, offset: offset)
            return gain * a + (1 - gain) * b
        }
    }

    private struct Voice {
        var phase = 0.5, delta = 0.0
        var left = Head(), right = Head()
        var gain = SIMD2<Double>.zero
    }

    private var voices = InlineArray<2, Voice>(repeating: Voice())
    private var feedbackHead = Head(), feedback = 0.0
    private var line = GSGridLine(), lag = GSOutputLag()
    private var dc = GSFirstOrder(), output = GSStereoOutput()
    private var step = 1.0
    private var two = false
    private var p = SIMD32<UInt8>.zero

    func configure(sampleRate: Double) {
        step = sampleRate / 32_000
        line.configure(rate: sampleRate)
        output.configure(sampleRate: sampleRate)
        lag = GSOutputLag(delay: step)
        dc.highPass(tan(.pi * 19.88 / sampleRate))
        setType(0x0160)
    }

    func reset() {
        line.frame = 0
        voices = .init(repeating: Voice())
        feedbackHead = Head()
        dc.clear(); lag.clear()
        output.clear()
        update()
    }

    func setType(_ type: UInt16) {
        two = type == 0x0160
        p = .zero
        p.lowHalf = two ? SIMD16(71,62,0,127,59,66,0,0,2,64,0,0,0,0,0,48)
                        : SIMD16(71,64,84,95,2,64,0,0,0,0,0,0,0,0,0,64)
        p[16] = 64; p[17] = two ? 64 : 58; p[19] = two ? 95 : 127
        reset()
    }

    func setParameter(_ index: Int, value: UInt8) {
        guard (0..<20).contains(index), value <= 127 else { return }
        if (index == 0 || (two && index == 4)) && !(40...76).contains(value) { return }
        if index == (two ? 8 : 4) && value > 4 { return }
        p[index] = index == 1 || (two && index == 5) ? max(14, min(114, value)) : value
        update()
    }

    private func update() {
        let speeds = SIMD8<Double>(8,6,4,3,2,0,0,0)
        let width = 16_384 / speeds[Int(p[two ? 8 : 4])]
        for i in 0..<(two ? 2 : 1) {
            let base = i * 4
            let cents = (Int(p[base]) - 64) * 100 + (Int(p[base + 1]) - 64) * 2
            let ratio = exp2(Double(min(1200, max(-2400, cents))) / 1200)
            voices[i].delta = (1 - ratio) / (width * step)
            let code = Int(p[two ? base + 2 : 3])
            let pre = GSInsertGain.preDelay(code) * 32
            voices[i].left.set(base: pre - 1, width: width, empty: line.frame == 0)
            voices[i].right.set(base: pre, width: width, empty: line.frame == 0)
            if i == 0 { feedbackHead.set(base: pre + 1, width: width, empty: line.frame == 0) }
            let pan = Int(p[two ? base + 3 : 5])
            let balance = i == 0 ? GSInsertGain.balanceDry(Int(p[9])) : GSInsertGain.balanceWet(Int(p[9]))
            voices[i].gain = SIMD2(GSInsertGain.panLeft(pan), GSInsertGain.panRight(pan)) * (two ? balance : 1)
        }
        feedback = two ? 0 : GSInsertGain.feedbackGain(Int(p[2]))
        output.set(balance: Int(p[15]), low: Int(p[16]), high: Int(p[17]),
                   gain: GSInsertGain.levelGain(Int(p[19])) * GSInsertGain.stageGain)
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        var input = 0.5 * (lag.process(Double(left)) + Double(right)) * (two ? 255.0 / 128 : 127.0 / 128)
        for i in 0..<(two ? 2 : 1) {
            let phase = voices[i].phase + voices[i].delta
            voices[i].phase = phase - floor(phase)
        }
        if feedback != 0 {
            let phase = voices[0].phase - voices[0].delta * step
            input += feedback * feedbackHead.read(line, phase: phase, step: step, offset: 1)
        }
        line.write(dc.process(input))
        var taps = SIMD2<Double>.zero
        for i in 0..<(two ? 2 : 1) {
            let phase = voices[i].phase
            let ahead = phase + voices[i].delta * step
            let l = voices[i].left.read(line, phase: ahead, step: step)
            let r = voices[i].right.read(line, phase: phase, step: step)
            taps += voices[i].gain * SIMD2(l, r)
        }
        let y = output.process(Double(left), taps.x, Double(right), taps.y)
        return (Float(y.left), Float(y.right))
    }
}
