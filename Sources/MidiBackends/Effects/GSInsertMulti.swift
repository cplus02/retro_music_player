// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Swift adaptation of SpessaSynth Core 4a6935c3, guitar_multi.ts, conversion.ts,
// delay.ts and modulated_delay.ts. Shared by the instrument Multi programs.
import Foundation

struct GSMultiEQ {
    private var rate = 48_000.0
    private var channel = GSInsertFilter.Channel(), mid = GSInsertFilter.Peak()

    mutating func configure(sampleRate: Double) {
        rate = sampleRate
        mid.set(0, 0, 64, rate)
        clear()
    }

    mutating func clear() { channel.clear(); mid.clear() }

    mutating func setShelves(_ low: Int, _ high: Int) {
        let lo = tan(.pi * min(rate * 0.49, 224.5) / rate)
        let hi = tan(.pi * min(rate * 0.49, 3969) / rate)
        channel.setShelves(lo, Double(max(-12, min(12, low - 64))), hi, Double(max(-12, min(12, high - 64))))
    }

    mutating func setMid(_ frequency: Int, _ q: Int, _ gain: Int) {
        mid.set(frequency >> 3, min(4, q), gain, rate)
    }

    mutating func process(_ x: Double) -> Double { mid.process(channel.shelves(x)) }
}

struct GSMultiModulation {
    private var line = GSGridLine(), dc = GSFirstOrder(), tone = GSFirstOrder()
    private var a = GSFadedGrid(), b = GSFadedGrid(), loop = GSFadedGrid()
    private var rate = 48_000.0, step = 1.5, phase = 0.0, increment = 0.0
    private var feedback = 0.0, wet = 0.0, flanger = false, depth = 0.0
    private var smooth = SIMD2<Double>.zero

    mutating func configure(sampleRate: Double) {
        rate = sampleRate; step = sampleRate / 32_000
        line.configure(rate: rate, seconds: 0.014)
        dc.highPass(tan(.pi * 19.88 / rate))
        clear()
    }

    mutating func clear() {
        phase = 0; smooth = .zero; line.frame = 0
        dc.clear(); tone.clear(); place()
    }

    private mutating func place() {
        a.set(base: 16, depth: depth, empty: line.frame == 0, frame: line.frame)
        b.set(base: 16, depth: depth, empty: line.frame == 0, frame: line.frame)
        loop.set(base: 17, depth: depth, empty: line.frame == 0, frame: line.frame)
    }

    mutating func setHighPass(_ frequency: Double, _ gain: Double) {
        guard frequency > 0 else { tone.bypass(); return }
        tone.analog(gain, 0, tan(.pi * min(frequency, rate * 0.49) / rate))
    }

    mutating func update(_ flanger: Bool, _ speed: Int, _ depth: Int, _ feedback: Int, _ wet: Int) {
        self.flanger = flanger
        self.depth = GSInsertGain.modulationDepth(depth) * 32
        self.feedback = flanger ? GSInsertGain.feedbackGain(feedback) : 0
        self.wet = GSInsertGain.levelGain(wet)
        increment = 2 * GSInsertGain.rate2(speed) / rate
        place()
    }

    mutating func process(_ x: Double) -> (left: Double, right: Double) {
        phase += increment
        if phase >= 1 { phase -= 2 }
        var right = phase + (flanger ? 0 : 1)
        if right >= 1 { right -= 2 }
        smooth += SIMD2(abs(phase), abs(right)) - smooth
        let p = flanger ? smooth * smooth : smooth
        let dry = x * (127.0 / 128)
        var input = dry
        if feedback != 0 {
            input += feedback * loop.read(line, position: p.x, step: step, offset: 1, bandLimited: true)
        }
        line.write(tone.process(dc.process(input)))
        return (dry + wet * a.read(line, position: p.x, step: step), dry + wet * b.read(line, position: p.y, step: step))
    }
}

struct GSMultiDelay {
    private var line = GSGridLine(), dc = GSFirstOrder(), damp = GSFirstOrder(), loopDamp = GSFirstOrder()
    private var tap = GSFadedGrid(), loop = GSFadedGrid()
    private var step = 1.5, feedback = 0.0, wet = 0.0, ticks = 1.0

    mutating func configure(sampleRate: Double) {
        step = sampleRate / 32_000
        line.configure(rate: sampleRate, seconds: 0.64)
        dc.highPass(tan(.pi * 19.88 / sampleRate))
        clear()
    }

    mutating func clear() {
        line.frame = 0; dc.clear(); damp.clear(); loopDamp.clear(); place()
    }

    private mutating func place() {
        tap.set(base: ticks, empty: line.frame == 0, frame: line.frame)
        loop.set(base: ticks, depth: 1, empty: line.frame == 0, frame: line.frame)
    }

    mutating func update(_ time: Int, _ feedback: Int, _ wet: Int, _ damping: Int = 127) {
        ticks = Double(max(1, time * 160))
        place()
        damp.setDamp(damping, step: step); loopDamp.setDamp(damping, step: step)
        self.feedback = GSInsertGain.resonanceGain(feedback) * (127.0 / 128)
        self.wet = GSInsertGain.levelGain(wet) * (127.0 / 128)
    }

    mutating func process(_ left: Double, _ right: Double) -> (left: Double, right: Double) {
        let delayed = loop.read(line, position: 1, step: step, offset: 1, bandLimited: true)
        line.write(dc.process(0.5 * (left + right) + feedback * loopDamp.process(delayed)))
        let echo = wet * damp.process(tap.read(line, step: step))
        return (127.0 / 128 * left + echo, 127.0 / 128 * right + echo)
    }
}
