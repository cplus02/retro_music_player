// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Adapted for Swift from spessasus/spessasynth_core 4a6935c3: effects/three_d*,
// blocks/{positioner_3d,hrtf_pair,crosstalk_3d,output_mode_3d,delay,modulated_delay},
// conversion and delay_line. Shared histories, single-frame processing and
// separate patch selection and audio reset for Retro Music Player.

import Foundation

/// GS 01 44 / 57 (3D Chorus / Delay) and 01 70 / 71 (3D Auto / Manual).
final class GSInsertSpace {
    // Near ear: input and two feedback coefficients. Far ear: a one-pole
    // feedback and two taps of the near ear. Gains are in 1/128 units.
    private struct Direction {
        let a, b2, b4, f, g, d1, h, d2: Double

        init(_ a: Double, _ b2: Double, _ b4: Double, _ f: Double = 0,
             _ g: Double = 128, _ d1: Double = 0, _ h: Double = 0, _ d2: Double = 0) {
            self.a = a / 128; self.b2 = b2 / 128; self.b4 = b4 / 128
            self.f = f / 128; self.g = g / 128; self.h = h / 128
            self.d1 = d1; self.d2 = d2
        }
    }

    // 12-degree steps from behind to straight ahead. The fixed +/-90 degree
    // sources of Chorus and Delay use their own set, not an interpolation.
    private static let directions: InlineArray<16, Direction> = [
        Direction(101, 31, 6),
        Direction(105, 12, 32, 43, 74, 6, 2, 4),
        Direction(110, -2, 48, 60, 53, 12, 3, 7),
        Direction(118, -13, 57, 69, 40, 16, 5, 10),
        Direction(132, -24, 61, 77, 29, 19, 7, 13),
        Direction(148, -35, 61, 84, 20, 19, 9, 16),
        Direction(168, -45, 55, 90, 13, 21, 11, 19),
        Direction(188, -54, 44, 94, 8, 25, 13, 21),
        Direction(204, -59, 30, 95, 5, 28, 15, 21),
        Direction(208, -61, 20, 94, 4, 29, 17, 19),
        Direction(208, -61, 13, 92, 5, 27, 19, 16),
        Direction(204, -59, 7, 89, 5, 25, 22, 13),
        Direction(192, -54, 4, 85, 6, 22, 27, 10),
        Direction(176, -40, 2, 76, 7, 18, 36, 7),
        Direction(152, -23, 1, 40, 9, 13, 70, 4),
        Direction(128, 0, 0),
    ]
    private static let lateral = Direction(196, -57, 36, 95, 14, 22, 6, 27)

    private struct Pair {
        var near = GSGridLine(), far = GSGridLine()

        mutating func configure(_ rate: Double) {
            near.configure(rate: rate, seconds: 32.0 / 32_000)
            far.configure(rate: rate, seconds: 1.0 / 32_000)
        }

        mutating func clear() { near.frame = 0; far.frame = 0 }

        // Interpolate coefficients and tap gains on one shared history, not
        // the output of two independent filters. Far taps include this frame.
        mutating func process(_ x: Double, step: Double, a: Direction = lateral,
                              b: Direction = lateral, weight w: Double = 1) -> (near: Double, far: Double) {
            let v = 1 - w
            let n = (w * a.a + v * b.a) * x
                + (w * a.b2 + v * b.b2) * near.lagrange(2 * step - 1)
                + (w * a.b4 + v * b.b4) * near.lagrange(4 * step - 1)
            near.write(n)
            var f = (w * a.f + v * b.f) * far.lagrange(step - 1)
            f += w * (a.g * near.lagrange(a.d1 * step) + a.h * near.lagrange(a.d2 * step))
            if v != 0 { f += v * (b.g * near.lagrange(b.d1 * step) + b.h * near.lagrange(b.d2 * step)) }
            far.write(f)
            return (n, f)
        }
    }

    // Speaker crosstalk cancellation. Keep each ear's recursive filter running
    // even on headphones so switching back doesn't restart its history.
    private struct Shuffler {
        var ear = GSGridLine(), shuffled = GSGridLine()

        mutating func configure(_ rate: Double) {
            ear.configure(rate: rate, seconds: 18.0 / 32_000)
            shuffled.configure(rate: rate, seconds: 7.0 / 32_000)
        }

        mutating func clear() { ear.frame = 0; shuffled.frame = 0 }

        mutating func process(_ x: Double, step: Double, delay: Double) -> Double {
            ear.write(x)
            let t = 0.1015625 * ear.read(0) - 0.015625 * ear.lagrange(delay * step)
                + 0.53125 * shuffled.lagrange(step - 1) + 0.3828125 * shuffled.lagrange(7 * step - 1)
            shuffled.write(t)
            return shuffled.lagrange(7 * step)
        }
    }

    private struct Stage {
        var first = Pair(), second = Pair()
        var left = Shuffler(), right = Shuffler()

        mutating func configure(_ rate: Double) {
            first.configure(rate); second.configure(rate)
            left.configure(rate); right.configure(rate)
        }

        mutating func clear() {
            first.clear(); second.clear(); left.clear(); right.clear()
        }

        mutating func cancel(_ l: Double, _ r: Double, step: Double, delay: Double, gain: Double) -> SIMD2<Double> {
            let a = left.process(l, step: step, delay: delay)
            let b = right.process(r, step: step, delay: delay)
            let side = 4 * gain * (a - b)
            return SIMD2(l + side, r - side)
        }

        mutating func fixed(_ l: Double, _ r: Double, step: Double, gain: Double) -> SIMD2<Double> {
            let a = first.process(l, step: step)
            let b = second.process(r, step: step)
            return cancel(a.near + b.far, a.far + b.near, step: step, delay: 18, gain: gain)
        }
    }

    private struct Position {
        var phase = 0.0, target = 0.0, increment = 0.0
        var turning = false, moving = false
        var from = 15, to = 15, fade = 1.0

        mutating func setAzimuth(_ code: Int, jump: Bool) {
            let degrees = Double((min(30, (code - 2) / 4) - 15) * 12)
            let next = (degrees > 0 ? 1.0 : -1.0) * (1 - abs(degrees) / 180)
            guard jump || next != target else { return }
            target = next
            guard jump || !moving else { return }
            phase = target
            if fade >= 0.5 { from = to }
            to = Int((abs(target) * 15).rounded())
            fade = jump ? 1 : 0
        }

        mutating func advance(fadeStep: Double) -> (Int, Int, Double) {
            guard moving else {
                fade = min(1, fade + fadeStep)
                return (to, from, fade)
            }
            var next = phase + increment
            // When Turn is released, continue until crossing the requested
            // azimuth, including across the -1/+1 boundary at the front.
            if !turning {
                let delta = increment < 0 ? phase - target : target - phase
                let ahead = (delta.truncatingRemainder(dividingBy: 2) + 2).truncatingRemainder(dividingBy: 2)
                if ahead <= abs(next - phase) {
                    next = target
                    moving = false
                    to = Int((abs(target) * 15).rounded())
                    fade = 1
                }
            }
            phase = next >= 1 ? next - 2 : (next < -1 ? next + 2 : next)
            let level = abs(phase) * 15
            let segment = min(14, Int(level))
            let into = level - Double(segment)
            if (phase < 0 ? -increment : increment) > 0 {
                return (segment + 1, segment, min(1, 2 * into))
            }
            return (segment, segment + 1, min(1, 2 * (1 - into)))
        }
    }

    private static let speakerGain = 0.921875
    private var rate = 48_000.0, step = 1.5, rampStep = 0.0, fadeStep = 0.0
    private var inputLag = GSOutputLag(), outputLag = GSOutputLag()
    private var early = Stage(), normal = Stage(), position = Position()
    private var speaker = 0.0, target = 0.0, gain = 0.0
    private var line = GSGridLine(), dc = GSFirstOrder(), output = GSStereoOutput()
    private var taps = InlineArray<6, GSFadedGrid>(repeating: GSFadedGrid())
    private var damp = InlineArray<7, GSFirstOrder>(repeating: GSFirstOrder())
    private var loop = GSFadedGrid(), feedback = 0.0, levels = SIMD3<Double>.zero
    private var phase = 0.0, increment = 0.0, triangle = SIMD2<Double>.zero
    private var type: UInt16 = 0x0144
    private var p = SIMD32<UInt8>.zero

    func configure(sampleRate: Double) {
        rate = sampleRate
        step = rate / 32_000
        rampStep = Self.speakerGain / (0.04 * rate)
        fadeStep = 1 / ((46.0 / 32_000) * rate)
        inputLag = GSOutputLag(delay: step); outputLag = GSOutputLag(delay: step)
        early.configure(rate); normal.configure(rate)
        line.configure(rate: rate, seconds: 0.501)
        dc.highPass(tan(.pi * 19.88 / rate))
        output.configure(sampleRate: rate)
        setType(type)
    }

    func reset() {
        inputLag.clear(); outputLag.clear()
        early.clear(); normal.clear(); position = Position()
        line.frame = 0
        dc.clear(); output.clear()
        for i in 0..<7 { damp[i].clear() }
        phase = 0; triangle = .zero
        update(reset: true)
    }

    func setType(_ type: UInt16) {
        self.type = type
        p = .zero
        switch type {
        case 0x0144: p.lowHalf = SIMD16(10, 8, 72, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 64)
        case 0x0157: p.lowHalf = SIMD16(116, 106, 110, 80, 40, 64, 64, 127, 0, 0, 0, 0, 0, 0, 0, 48)
        case 0x0170: p[0] = 64; p[1] = 25; p[2] = 1; p[3] = 1
        case 0x0171: p[0] = 64
        default: break
        }
        if type == 0x0144 || type == 0x0157 { p[16] = 64; p[17] = 64 }
        p[19] = type == 0x0144 ? 80 : 127
        reset()
    }

    func setParameter(_ index: Int, value: UInt8) {
        guard (0..<20).contains(index), value <= 127 else { return }
        if value > 1 && (index == 14 || (type == 0x0170 && (index == 2 || index == 3))) { return }
        p[index] = value
        update()
    }

    private func update(reset: Bool = false) {
        target = p[14] == 1 ? 0 : Self.speakerGain
        gain = GSInsertGain.levelGain(Int(p[19])) * GSInsertGain.stageGain
        if type == 0x0170 || type == 0x0171 {
            if reset { speaker = target }
            position.setAzimuth(Int(p[0]), jump: reset)
            if type == 0x0170 {
                position.increment = (p[2] == 1 ? -2 : 2) * GSInsertGain.rate1(Int(p[1])) / rate
                position.turning = p[3] == 1
                if position.turning { position.moving = true }
            }
            return
        }
        speaker = target
        output.set(balance: Int(p[15]), low: Int(p[16]), high: Int(p[17]), gain: gain)
        let empty = line.frame == 0
        if type == 0x0144 {
            increment = 2 * GSInsertGain.rate1(Int(p[1])) / rate
            let pre = GSInsertGain.preDelay(Int(p[0])) * 32
            let depth = 25_395 * (exp(0.00546 * Double(p[2])) - 1) / 64
            for i in 0..<4 {
                taps[i].set(base: max(0, pre - Double(i >> 1)), depth: depth, empty: empty)
            }
        } else if type == 0x0157 {
            for i in 0..<3 {
                let time = GSInsertGain.delay3Ticks(Int(p[i]))
                taps[i].set(base: time, empty: empty)
                taps[i + 3].set(base: time - 1, empty: empty)
                if i == 0 { loop.set(base: time, depth: 1, empty: empty) }
                levels[i] = GSInsertGain.levelGain(Int(p[4 + i]))
            }
            feedback = GSInsertGain.feedbackGain(Int(p[3]))
            setDamp(Int(p[7]))
        }
    }

    private func setDamp(_ code: Int) {
        for i in 0..<7 { damp[i].setDamp(code, step: step) }
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        let l = Double(left), r = Double(right)
        let x = 0.5 * (inputLag.process(l) + r)
        let wet: SIMD2<Double>
        switch type {
        case 0x0144: wet = chorus(x)
        case 0x0157: wet = delay(x)
        case 0x0170, 0x0171:
            let (a, b, w) = position.advance(fadeStep: fadeStep)
            let ears = normal.first.process(x, step: step, a: Self.directions[a], b: Self.directions[b], weight: w)
            if speaker < target { speaker = min(target, speaker + rampStep) }
            else if speaker > target { speaker = max(target, speaker - rampStep) }
            let onLeft = position.phase < 0
            let y = normal.cancel(onLeft ? ears.near : ears.far, onLeft ? ears.far : ears.near,
                                  step: step, delay: 12, gain: speaker)
            return (Float(y.x * gain), Float(outputLag.process(y.y * gain)))
        default: return (left, right)
        }
        let y = output.process(l, wet.x, r, wet.y)
        return (Float(y.left), Float(y.right))
    }

    // Left and right outputs need independent 3D histories: the left reads
    // each voice one hardware tick earlier, compensating for the input lag.
    private func chorus(_ x: Double) -> SIMD2<Double> {
        phase += increment
        if phase >= 1 { phase -= 2 }
        let other = phase + 1
        triangle += SIMD2(abs(phase), abs(other >= 1 ? other - 2 : other)) - triangle
        line.write(dc.process(x))
        var v = SIMD4<Double>.zero
        for i in 0..<4 { v[i] = taps[i].read(line, position: triangle[i & 1], step: step) }
        let l = early.fixed(v[2], v[3], step: step, gain: speaker)
        let r = normal.fixed(v[0], v[1], step: step, gain: speaker)
        return SIMD2(l.x, r.y)
    }

    private func delay(_ x: Double) -> SIMD2<Double> {
        let previous = loop.read(line, position: 1, step: step, offset: 1, bandLimited: true)
        line.write(dc.process(x + damp[6].process(previous) * feedback))
        var v = SIMD8<Double>.zero
        for i in 0..<6 { v[i] = levels[i % 3] * damp[i].process(taps[i].read(line, step: step)) }
        let l = early.fixed(v[4], v[5], step: step, gain: speaker)
        let r = normal.fixed(v[1], v[2], step: step, gain: speaker)
        return SIMD2(l.x + v[3], r.y + v[0])
    }
}

private extension GSGridLine {
    // Four-point, causal Lagrange read for the short recursive 3D paths.
    func lagrange(_ delay: Double) -> Double {
        if delay <= 0 { return read(0) }
        let whole = Int(delay)
        if delay == Double(whole) { return read(whole) }
        let first = max(0, whole - 1)
        let t = delay - Double(first)
        return -read(first) * (t - 1) * (t - 2) * (t - 3) / 6
            + read(first + 1) * t * (t - 2) * (t - 3) / 2
            - read(first + 2) * t * (t - 1) * (t - 3) / 2
            + read(first + 3) * t * (t - 1) * (t - 2) / 6
    }
}
