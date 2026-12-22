// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Adapted for Swift from spessasus/spessasynth_core 4a6935c3: stereo_delay,
// modulation_delay, tap_delay, time_control_delay, blocks/{delay,modulated_delay,
// mono_mix}, conversion and first_order_filter. Shared, preallocated lines;
// resetting the audio state is separate from selecting a factory patch.

import Foundation

/// GS 01 50–54. Delay positions are in 32 kHz samples, not host frames.
final class GSInsertDelay {
    private struct Line {
        var memory = GSGridLine()
        var dc = GSFirstOrder(), damp = GSFirstOrder()
        var loop = GSFadedGrid()

        mutating func configure(rate: Double, seconds: Double) {
            memory.configure(rate: rate, seconds: seconds)
            dc.highPass(tan(.pi * 19.88 / rate))
        }

        mutating func clear() {
            memory.frame = 0
            dc.clear(); damp.clear()
        }

        // Read before writing: remove one host frame, not one hardware tick.
        mutating func feedback(_ delay: Double, step: Double) -> Double {
            let y = loop.read(memory, position: delay, step: step, offset: 1, bandLimited: true)
            return damp.process(y)
        }

        mutating func write(_ input: Double, feedback: Double) {
            memory.write(dc.process(input * (127.0 / 128) + feedback))
        }
    }

    private struct Tap {
        var left = GSFadedGrid(), right = GSFadedGrid()
        var gain = SIMD2<Double>.zero
    }

    private struct Modulator {
        var memory = GSGridLine(), read = GSFadedGrid()
        var triangle = 0.0

        mutating func clear() {
            memory.frame = 0
            triangle = 0
        }

        mutating func process(_ x: Double, phase: Double, step: Double) -> Double {
            triangle += abs(phase >= 1 ? phase - 2 : phase) - triangle
            memory.write(abs(x) < 1e-30 ? 0 : x)
            return read.read(memory, position: triangle, step: step)
        }
    }

    private var leftLine = Line(), rightLine = Line()
    private var taps = InlineArray<4, Tap>(repeating: Tap())
    private var dampL = GSFirstOrder(), dampR = GSFirstOrder()
    private var modL = Modulator(), modR = Modulator()
    private var lag = GSOutputLag(), output = GSStereoOutput()
    private var phase = 0.0, increment = 0.0, phaseOffset = 0.0
    private var position = 0.0, target = 0.0, slew = 0.0
    private var step = 1.0, feedback = 0.0
    private var type: UInt16 = 0x0150
    private var p = SIMD32<UInt8>.zero

    func configure(sampleRate: Double) {
        step = sampleRate / 32_000
        leftLine.configure(rate: sampleRate, seconds: 1)
        rightLine.configure(rate: sampleRate, seconds: 0.5)
        modL.memory.configure(rate: sampleRate, seconds: 0.05)
        modR.memory.configure(rate: sampleRate, seconds: 0.05)
        lag = GSOutputLag(delay: step)
        output.configure(sampleRate: sampleRate)
        setType(type)
    }

    func reset() {
        leftLine.clear(); rightLine.clear()
        dampL.clear(); dampR.clear()
        lag.clear(); output.clear()
        modL.clear(); modR.clear()
        phase = 0; position = 0
        update() // Empty lines take the current tap settings without a fade.
    }

    func setType(_ type: UInt16) {
        let patch: SIMD16<UInt8> = switch type {
        case 0x0150: SIMD16(101, 116, 88, 1, 0, 0, 0, 127, 0, 0, 0, 0, 0, 0, 0, 48)
        case 0x0151: SIMD16(90, 108, 88, 1, 12, 21, 90, 127, 0, 0, 0, 0, 0, 0, 0, 40)
        case 0x0152: SIMD16(20, 0, 7, 80, 127, 127, 127, 127, 0, 0, 0, 0, 0, 0, 0, 48)
        case 0x0153: SIMD16(60, 20, 40, 0, 127, 127, 127, 127, 80, 127, 0, 0, 0, 0, 0, 48)
        case 0x0154: SIMD16(60, 80, 80, 127, 64, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 48)
        default: .zero
        }
        self.type = type
        p = .zero
        p.lowHalf = patch
        p[16] = 64; p[17] = 64; p[19] = 127
        reset()
    }

    func setParameter(_ index: Int, value: UInt8) {
        guard (0..<20).contains(index), value <= 127 else { return }
        if type == 0x0150 && (3...5).contains(index) && value > 1 { return }
        if type == 0x0151 && index == 3 && value > 1 { return }
        let tapTime = (type == 0x0152 && index < 3) || (type == 0x0153 && index < 4)
        p[index] = tapTime ? min(115, value) : value
        update()
    }

    private func update() {
        let empty = leftLine.memory.frame == 0
        var feedbackIndex = 2, hfIndex = 7
        switch type {
        case 0x0150, 0x0151:
            let l = Self.stereoTime(Int(p[0])), r = Self.stereoTime(Int(p[1]))
            taps[0].left.set(base: l, empty: empty)
            taps[0].right.set(base: r, empty: empty)
            leftLine.loop.set(base: l, depth: 1, empty: empty)
            // Cross mode pauses this read. A simultaneous time and mode change
            // starts the fade now, even when the last read was many frames ago.
            rightLine.loop.set(base: r, depth: 1, empty: empty, frame: rightLine.memory.frame)
            if type == 0x0151 {
                increment = 2 * GSInsertGain.rate1(Int(p[4])) / (step * 32_000)
                let depth = 25_395 * (exp(0.00546 * Double(p[5])) - 1) / 16
                phaseOffset = min(1, Double(p[6]) / 90)
                modL.read.set(base: 0, depth: depth, empty: empty)
                modR.read.set(base: 0, depth: depth, empty: empty)
            } else {
                taps[0].gain = SIMD2(p[4] == 1 ? -0.5 : 1, p[5] == 1 ? -0.5 : 1)
            }
        case 0x0152, 0x0153:
            let quad = type == 0x0153
            feedbackIndex = quad ? 8 : 3
            hfIndex = quad ? 9 : 7
            let pans = SIMD4<Double>(-103, 77, 51, 25) / 128
            for i in 0..<(quad ? 4 : 3) {
                let time = Self.monoTime(Int(p[i]), breakpoint: 70)
                taps[i].left.set(base: time - 1, empty: empty)
                taps[i].right.set(base: time, empty: empty)
                if i == 0 { leftLine.loop.set(base: time, depth: 1, empty: empty) }
                let pan = quad ? SIMD2(pans[i], pans[3 - i]) : SIMD2(i == 2 ? 0 : 1.0, i == 1 ? 0 : 1.0)
                taps[i].gain = pan * GSInsertGain.levelGain(Int(p[4 + i]))
            }
        case 0x0154:
            hfIndex = 3
            target = Self.monoTime(Int(p[0]), breakpoint: 80) * (127.0 / 128)
            let words = SIMD16<Double>(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 16, 32, 64, 128, 255)
            let tick = 1 / (32_000 * (8.192 / words[Int(p[1]) >> 3]))
            slew = 1 - pow(1 - tick, 1 / step)
            // Move with the slew, not a crossfade. The left tap leads by one tick.
            taps[0].left.set(base: -1, depth: 1, empty: empty)
            taps[0].right.set(base: 0, depth: 1, empty: empty)
            leftLine.loop.set(base: 1, depth: 1, empty: empty)
            taps[0].gain = SIMD2(GSInsertGain.panLeft(Int(p[4])), GSInsertGain.panRight(Int(p[4])))
        default: return
        }
        feedback = GSInsertGain.feedbackGain(Int(p[feedbackIndex]))
        setDamp(Int(p[hfIndex]))
        output.set(balance: Int(p[15]), low: Int(p[16]), high: Int(p[17]),
                   gain: GSInsertGain.levelGain(Int(p[19])) * GSInsertGain.stageGain)
    }

    // Dly1 and Dly2 differ only in where the steps change from 5 ms to 10 ms.
    private static func monoTime(_ value: Int, breakpoint: Int) -> Double {
        Double(min(1000, 200 + 5 * (value + max(0, value - breakpoint))) * 32)
    }

    private static func stereoTime(_ value: Int) -> Double {
        switch value {
        case ...90: max(1, GSInsertGain.preDelay(value) * 32)
        case 91...116: Double((40 + (value - 90) * 10) * 32)
        default: Double(min(500, 300 + (value - 116) * 20) * 32)
        }
    }

    private func setDamp(_ value: Int) {
        dampL.setDamp(value, step: step); dampR.setDamp(value, step: step)
        leftLine.damp.setDamp(value, step: step); rightLine.damp.setDamp(value, step: step)
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        let l = Double(left), r = Double(right)
        let echo: SIMD2<Double>
        switch type {
        case 0x0150, 0x0151: echo = stereo(l, r)
        case 0x0152...0x0154: echo = mono(0.5 * (lag.process(l) + r))
        default: return (left, right)
        }
        let result = output.process(l, echo.x, r, echo.y)
        return (Float(result.left), Float(result.right))
    }

    private func stereo(_ l: Double, _ r: Double) -> SIMD2<Double> {
        // Cross mode: left to right takes two ticks, right to left is immediate.
        let cross = p[3] == 1
        let fromLeft = leftLine.feedback(cross ? 2 : 1, step: step)
        let intoRight = cross ? fromLeft : rightLine.feedback(1, step: step)
        rightLine.write(r, feedback: intoRight * feedback)
        let y = dampR.process(taps[0].right.read(rightLine.memory, step: step))
        leftLine.write(l, feedback: (cross ? y : fromLeft) * feedback)
        let x = dampL.process(taps[0].left.read(leftLine.memory, step: step))
        if type == 0x0150 { return SIMD2(x, y) * taps[0].gain }
        phase += increment
        if phase >= 1 { phase -= 2 }
        return SIMD2(modL.process(x, phase: phase, step: step),
                     modR.process(y, phase: phase + phaseOffset, step: step))
    }

    private func mono(_ x: Double) -> SIMD2<Double> {
        let moving = type == 0x0154
        if moving { position += slew * (target - position) }
        let loop = leftLine.feedback(moving ? position : 1, step: step)
        leftLine.write(x, feedback: loop * feedback)
        var sum = SIMD2<Double>.zero
        let count = moving ? 1 : (type == 0x0152 ? 3 : 4)
        for i in 0..<count {
            let l = taps[i].left.read(leftLine.memory, position: position, step: step)
            let r = taps[i].right.read(leftLine.memory, position: position, step: step)
            // Triple/Quad damp only the feedback, never the output taps.
            let wet = moving ? SIMD2(dampL.process(l), dampR.process(r)) : SIMD2(l, r)
            sum += taps[i].gain * wet
        }
        return sum
    }
}
