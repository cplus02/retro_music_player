// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Swift adaptation of spessasus/spessasynth_core 4a6935c3, GS DSP
// effects/lo_fi_{1,2}, blocks/{lofi_quantizer,noise_generator}.
// Single-frame rendering with preallocated lines and shared compressor DSP.

import Foundation

final class GSInsertLoFi {
    private var rate = 48_000.0, step = 1.5
    private var two = false, p = SIMD32<UInt8>.zero
    private var inputLag = GSOutputLag(), outputLag = GSOutputLag()
    private var left = Channel(), right = Channel()
    private var dry = 0.0, wet = 0.0, gain = 0.0, gainL = 0.0, gainR = 0.0

    // 01 72: compressor and dry path run together, including during bypass.
    private let compressor = GSDynamics()
    private var pre = GSFirstOrder(), post = GSFirstOrder(), dip = GSSection()
    private var dryLine = GSGridLine(), holdLine = GSGridLine()
    private var blocker = GSFirstOrder(), smoothing = GSFirstOrder()
    private var latency = 0, untilHold = 0.0, held = 0.0, period = 0.0
    private var steps = 0.0, offset = 0.0, sign = 0.0

    // 01 73: both channels share the radio and surface noise generators.
    private var noise = Noise(), radioFilter = GSFirstOrder()
    private var phase = 0.0, radioStep = 0.0, spread = 0.0
    private var seed: Int32 = 7
    private static let inputGain = 2 * GSInsertGain.stageGain

    func configure(sampleRate: Double) {
        rate = sampleRate
        step = rate / 32_000
        latency = step == floor(step) ? 0 : 8
        inputLag = GSOutputLag(delay: step)
        outputLag = GSOutputLag(delay: step)
        dryLine.configure(rate: rate, seconds: 0)
        holdLine.configure(rate: rate, seconds: 0)
        compressor.configure(sampleRate: rate)
        compressor.setType(0x0130)
        let dc = warp(19.88)
        blocker.highPass(dc); left.dc.highPass(dc); right.dc.highPass(dc)
        smoothing.loFiLowPass(warp(8000), 127.0 / 128)
        let scale = 32_000 / rate
        radioFilter.analog(1.0 / 3, scale, (1.0 / 3) * scale)
        radioStep = (32_000.0 / 17) / rate
        spread = 0.49 * sqrt(3 * step)
        noise.tick = 1 / scale
        noise.whiteGain = sqrt(noise.tick) / 32
        setType(0x0172)
    }

    func reset() {
        inputLag.clear(); outputLag.clear()
        left.clear(); right.clear()
        compressor.reset()
        pre.clear(); post.clear(); dip.clear()
        blocker.clear(); smoothing.clear()
        holdLine.frame = 0; dryLine.frame = 0
        held = 0; untilHold = step
        noise.clear(); radioFilter.clear()
        phase = 0; seed = 7
    }

    func setType(_ type: UInt16) {
        two = type == 0x0173
        p = .zero
        p.lowHalf = two ? SIMD16(1,1,36,0,64,1,127,0,0,127,0,0,127,0,1,127)
                        : SIMD16(1,5,1,0,0,0,0,0,0,0,0,0,0,0,0,127)
        p[16] = 64; p[17] = 64; p[18] = 64; p[19] = 127
        reset()
        update()
    }

    func setParameter(_ index: Int, value: UInt8) {
        guard (0..<20).contains(index), value <= 127 else { return }
        let limits: SIMD16<UInt8> = two ? SIMD16(5,2,127,127,127,1,127,127,3,127,127,1,127,127,1,127)
                                       : SIMD16(5,8,5,127,127,127,127,127,127,127,127,127,127,127,127,127)
        if index < 16 && value > limits[index] { return }
        p[index] = value
        update()
    }

    private func warp(_ hz: Double) -> Double { tan(.pi * min(hz, rate * 0.49) / rate) }

    private func update() {
        if two {
            left.setShape(Int(p[0]), right: false, type: p[1], cut: p[2], rate: rate)
            right.setShape(Int(p[0]), right: true, type: p[1], cut: p[2], rate: rate)
            noise.set(p, rate: rate)
        } else {
            let gains = SIMD8<UInt8>(0,1,1,2,2,3,0,0)
            compressor.setParameter(2, value: gains[Int(p[0])])
            if p[0] == 2 || p[0] == 4 {
                pre.loFiLowPass(warp((32_000 / .pi) * atan(75.0 / 181)), 74.0 / 75)
            } else { pre.set(127.0 / 128, 0, 0) }
            let type = Int(p[1])
            steps = type < 3 ? 16_384 : 1024
            sign = type < 6 ? -1 : 1
            offset = type < 3 ? 1.0 / 1024 : (type < 6 ? 1.0 / 64 : 0.25)
            period = Double(2 + type % 3) * step
            if p[2] > 0 {
                let odd = p[2] % 2 == 1
                let pole = (odd ? 113.0 : 93) / 128
                let hz = (32_000 / Double.pi) * atan((1 - pole) / (1 + pole))
                post.analog((odd ? 242.0 : 220) / 128 / (1 + pole), 0, warp(hz))
                let i = (Int(p[2]) - 1) / 2
                let w = warp(SIMD3(978.065, 997.345, 992.619)[i])
                dip.poleZero(w, SIMD3(1.0018, 0.50422, 0.25573)[i], w, SIMD3(4.11552, 1.96136, 1.02292)[i])
            }
        }
        dry = GSInsertGain.panLeft(Int(p[15])); wet = GSInsertGain.panRight(Int(p[15]))
        let bass = max(-12, min(12, Double(p[16]) - 64)), treble = max(-12, min(12, Double(p[17]) - 64))
        left.low.lowShelf(warp(224.5), dB: bass); right.low.lowShelf(warp(224.5), dB: bass)
        left.high.highShelf(warp(3969), dB: treble); right.high.highShelf(warp(3969), dB: treble)
        gain = GSInsertGain.levelGain(Int(p[19])) * (two ? 127.0 / 256 : GSInsertGain.stageGain / (127.0 / 256))
        gainL = GSInsertGain.panLeft(Int(p[18])) * gain
        gainR = GSInsertGain.panRight(Int(p[18])) * gain
    }

    func process(left l: Float, right r: Float) -> (left: Float, right: Float) {
        if two { return shaper(Double(l), Double(r)) }
        let a = inputLag.process(clip(Double(l), 64.0 / 127))
        let x = 0.5 * (a + clip(Double(r), 64.0 / 127)) * (127.0 / 256 * 127 / 128)
        let now = left.dc.process(x)
        dryLine.write(now)
        let compressed = compressor.processMono(x)
        var y = quantize((127.0 / 128) * pre.process(p[0] > 0 ? compressed : now))
        if p[2] > 0 { y = clip(dip.process(clip(post.process(y)))) }
        let out = left.eq(wet * y + dry * dryLine.read(latency))
        return (Float(clip(out * gainL, 127.0 / 256)), Float(clip(outputLag.process(out * gainR), 127.0 / 256)))
    }

    private func quantize(_ x: Double) -> Double {
        let q = sign * (x * steps).rounded(.towardZero) / steps
        let d = blocker.process(clip(q + offset))
        holdLine.write(d)
        if untilHold < 1 - 1e-9 {
            // Fractional 32 kHz instants need eight newer samples for the sinc read.
            held = latency == 0 ? d : holdLine.bandRead(Double(latency) - max(0, untilHold))
            untilHold += period
        }
        untilHold -= 1
        return smoothing.process(held)
    }

    private func shaper(_ l: Double, _ r: Double) -> (Float, Float) {
        let bed = noise.process()
        // Immutable captures avoid two heap boxes per frame in render().
        let modulator: Double, radio: Double
        if p[3] >= 125 {
            phase += radioStep
            if phase >= 1 { phase -= 1 }
            seed = seed &* 1_664_525 &+ 1_013_904_223
            radio = 0.078 * radioFilter.process(spread * (Double(seed) / 2_147_483_648) - 0.27)
            modulator = 0.156 * sin(2 * .pi * phase)
        } else {
            modulator = 0
            radio = 0
        }
        let detune = Double(p[3]) / 128
        func render(_ channel: inout Channel, _ input: Double) -> Double {
            let h = clip(channel.dc.process(input * Self.inputGain))
            let faded = (1 - detune) * channel.shape(h)
            let tuned = faded + detune * clip(4 * modulator * (faded + Double(p[4]) / 128 * radio))
            return channel.eq(wet * clip(tuned + bed) + dry * h)
        }
        if p[14] == 1 {
            return (Float(render(&left, l) * gain), Float(render(&right, r) * gain))
        }
        let y = render(&left, 0.5 * (inputLag.process(l) + r))
        return (Float(y * gainL), Float(outputLag.process(y * gainR)))
    }

    private struct Channel {
        var dc = GSFirstOrder(), filter = GSFirstOrder(), low = GSFirstOrder(), high = GSFirstOrder()
        var coefficients = SIMD3<Double>.zero

        mutating func clear() { dc.clear(); filter.clear(); low.clear(); high.clear() }
        mutating func eq(_ x: Double) -> Double { high.process(low.process(x)) }

        mutating func setShape(_ index: Int, right: Bool, type: UInt8, cut: UInt8, rate: Double) {
            let shapes: InlineArray<6, SIMD3<Double>> = [
                SIMD3(92,0,0), SIMD3(72,23,3), SIMD3(66,19,12), SIMD3(55,26,17), SIMD3(37,37,37), SIMD3(38,75,15)
            ]
            coefficients = (shapes[index] + (right && index != 0 ? SIMD3(1,-1,1) : .zero)) / 128
            if type == 0 { filter.set(127.0 / 128, 0, 0) }
            else { filter.loFiColumn(cut, rate: rate, high: type == 2, bypass: false) }
        }

        mutating func shape(_ h: Double) -> Double {
            let c = coefficients
            let y = clip(c.x * h + c.y * clip(4 * h * abs(h)) + c.z * clip(16 * h * h * h))
            return clip((127.0 / 128) * clip(filter.process(clip(2 * y))))
        }
    }

    private struct Noise {
        var whiteFilter = GSFirstOrder(), discFilter = GSFirstOrder(), humFilter = GSFirstOrder()
        var whiteLevel = 0.0, discLevel = 0.0, humLevel = 0.0, whiteGain = 0.0
        var pink = false, random = false
        var tick = 1.0, untilTick = 1.0, humWord = 0.0, discWord = 0.0
        var saw = 0.0, hum = 0.0, disc = SIMD2<Double>.zero, track = 0
        var white1: Float = 0, white2: Float = 0, age = 0, random32: UInt32 = 1
        static let initial = Float(1e-5), epsilon = Float(1e-8)
        static let click = 0.5 / (0.50006103515625 + 1e-5)

        mutating func clear() {
            whiteFilter.clear(); discFilter.clear(); humFilter.clear()
            saw = Double(Self.initial); hum = saw; disc = .init(repeating: saw)
            track = 0; untilTick = 1
            white1 = Self.initial; white2 = Self.initial; age = 0; random32 = 1
        }

        mutating func set(_ p: SIMD32<UInt8>, rate: Double) {
            pink = p[5] == 1; random = p[8] == 3
            discWord = SIMD4<Double>(0x048c, 0x0624, 0x0aa4, 0x048c)[Int(p[8])] / 16_777_216
            humWord = (p[11] == 0 ? 0x0666 : 0x07ae) / 524_288.0
            whiteFilter.loFiColumn(p[6], rate: rate)
            discFilter.loFiColumn(p[9], rate: rate)
            humFilter.loFiColumn(p[12], rate: rate)
            whiteLevel = GSInsertGain.levelGain(Int(p[7]))
            discLevel = GSInsertGain.levelGain(Int(p[10]))
            humLevel = GSInsertGain.levelGain(Int(p[13]))
        }

        private func wrap(_ x: Double) -> Double {
            var v = Float(x) + Self.epsilon
            while v < -1 { v += 2 }
            while v >= 1 { v -= 2 }
            return Double(v)
        }

        private func clamp(_ x: Double) -> Double { clip(Double(Float(x) + Self.epsilon)) }

        mutating func process() -> Double {
            // Disc rotation uses two interleaved phases, advanced on alternate ticks.
            untilTick -= 1
            while untilTick < 1e-9 {
                saw = wrap(saw + 0.03125)
                hum = wrap(hum + 1.5625e-7 + humWord)
                disc[track] = wrap(disc[track] + 4.8828e-9 + discWord)
                track = 1 - track
                untilTick += tick
            }
            let rotation = disc[1 - track]
            let noise = (pink ? saw : 1) * white() * whiteGain
            let edge = 0.5 * clamp(0.5 * abs(saw))
            var click = clamp(abs(rotation)) >= Self.click ? edge + 0.125 : 0
            if random {
                let offset = 2 * clamp((127.0 / 128) * abs(hum)) - rotation + 5e-6
                if clamp(abs(wrap(offset))) >= Self.click { click += edge }
            }
            return whiteLevel * whiteFilter.process(noise) + discLevel * discFilter.process(click)
                + humLevel * humFilter.process(hum < 0 ? 1.0 / 16 : 0)
        }

        private mutating func white() -> Double {
            if tick != 1 {
                random32 ^= random32 << 13
                random32 ^= random32 >> 17
                random32 ^= random32 << 5
                return Double(Int32(bitPattern: random32)) / 2_147_483_648
            }
            // At 32 kHz every Float rounding matters to this chaotic recursion.
            let eighth = 0.125 + Self.epsilon
            let first = age > 0 ? eighth : Self.initial
            let second = age > 1 ? eighth : Self.initial
            age = min(age + 1, 2)
            let constant = 0.25 * eighth + (first * 1.5 + 0.625 * second)
            let value = wrap(Double(3 * white1 + constant + 0.25 * white2))
            white2 = white1; white1 = Float(value)
            return value
        }
    }
}

private func clip(_ x: Double, _ limit: Double = 1) -> Double { max(-limit, min(limit, x)) }

private extension GSFirstOrder {
    mutating func loFiLowPass(_ w: Double, _ gain: Double) {
        let b = gain * w / (1 + w)
        set(b, b, (1 - w) / (1 + w))
    }

    mutating func loFiColumn(_ value: UInt8, rate: Double, high: Bool = false, bypass: Bool = true) {
        let i = Int(value >> 3)
        if bypass && i == 15 { set(127.0 / 128, 0, 0); return }
        let a = SIMD16<Double>(3,4,5,6,7,9,11,14,18,21,26,31,37,45,53,64)[i]
        let pole = SIMD16<Double>(122,120,118,116,113,109,105,100,93,86,77,66,53,39,22,0)[i] / 128
        let hz = (32_000 / Double.pi) * atan((1 - pole) / (1 + pole))
        let w = tan(.pi * min(hz, rate * 0.49) / rate)
        if high { analog(2 * (128 - a) / 128 / (1 + pole), 0, w) }
        else { loFiLowPass(w, 2 * a / 128 / (1 - pole)) }
    }
}
