// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Swift adaptation of spessasus/spessasynth_core 4a6935c3, gs/implementation/dsp/
// effects/{rhodes_multi,keyboard_multi,guitar_multi}, blocks/{ring_modulator,
// pitch_shifter,modulated_delay,tremolo} and conversion. The two programs share
// the preallocated line and tap pair for the chorus and the single pitch voice.

import Foundation

/// GS 04 06 Rhodes Multi and 05 00 Keyboard Multi.
final class GSInsertKeys {
    private static let full = 127.0 / 128
    private var type: UInt16 = 0x0406
    private var p = InlineArray<20, Int>(repeating: 0)
    private var rate = 48_000.0, step = 1.5, gain = 0.0
    private var inputLag = GSOutputLag(), outputLag = GSOutputLag()
    private var left = GSInsertFilter.Channel(), right = GSInsertFilter.Channel()
    private var phaser = GSPhaser(), phaserWet = 0.0
    private var line = GSGridLine(), lineDC = GSFirstOrder()
    private var a = GSFadedGrid(), b = GSFadedGrid(), loop = GSFadedGrid()

    private var enhance = 0.0, chorusWet = 0.0, feedback = 0.0
    private var tone = GSFirstOrder(), dcL = GSFirstOrder(), dcR = GSFirstOrder()
    private var chorusPhase = 0.0, chorusDelta = 0.0, triangle = SIMD2<Double>.zero
    private var tremoloPhase = 0.0, tremoloDelta = 0.0, depth = 0.0, rest = 0.0
    private var smoothed = 0.0, smoothing = 0.0

    private var ringPhase = 0.0, ringDelta = 0.0, ringDry = 0.0, ringWet = 0.0
    private var midL = GSInsertFilter.Peak(), midR = GSInsertFilter.Peak(), presetBand = true
    private var pitchPhase = 0.5, pitchDelta = 0.0, pitchDry = 0.0, pitchWet = 0.0
    private var delay = GSMultiDelay()

    func configure(sampleRate: Double) {
        precondition(sampleRate.isFinite && sampleRate > 0)
        rate = sampleRate; step = rate / 32_000
        inputLag = GSOutputLag(delay: step); outputLag = GSOutputLag(delay: step)
        left.configure(rate); right.configure(rate)
        phaser.configure(sampleRate: rate)
        line.configure(rate: rate, seconds: 0.257)
        delay.configure(sampleRate: rate)
        let dc = tan(.pi * 19.88 / rate)
        lineDC.highPass(dc); dcL.highPass(dc); dcR.highPass(dc)
        smoothing = 1 - exp(-2 * .pi * 50 / rate)
        midL.set(0, 0, 64, rate) // Initialize the shared peaking table before rendering.
        setType(type)
    }

    func reset() {
        inputLag.clear(); outputLag.clear()
        left.clear(); right.clear(); midL.clear(); midR.clear()
        phaser.clear(); delay.clear()
        line.frame = 0; lineDC.clear(); tone.clear(); dcL.clear(); dcR.clear()
        chorusPhase = 0; triangle = .zero; tremoloPhase = 0; smoothed = 0
        pitchPhase = 0.5; ringPhase = 0
        update()
    }

    func setType(_ type: UInt16) {
        switch type {
        case 0x0406:
            p = [64, 64, 36, 16, 32, 16, 64, 0, 127, 10, 8, 64, 104, 127, 1, 2, 60, 64, 1, 127]
            left.low.bypass(); left.high.bypass(); right.low.bypass(); right.high.bypass()
        case 0x0500:
            p = [50, 20, 67, 0, 2, 69, 61, 71, 64, 0, 39, 36, 8, 90, 80, 75, 20, 64, 40, 96]
            presetBand = true
        default: return
        }
        self.type = type
        reset()
    }

    func setParameter(_ index: Int, value: UInt8) {
        guard p.indices.contains(index), value <= 127, p[index] != Int(value) else { return }
        if type == 0x0406 {
            if (index == 7 || index == 14 || index == 18) && value > 1 { return }
            if index == 15 && value > 4 { return }
        } else {
            if (index == 4 || index == 9) && value > 4 { return }
            if index == 7 && !(40...76).contains(value) { return }
            if (3...5).contains(index) { presetBand = false }
        }
        p[index] = Int(value)
        update()
    }

    private func update() {
        let i = type == 0x0406 ? 2 : 11
        phaser.set(manual: p[i], rate: GSInsertGain.rate2(p[i + 1]), depth: p[i + 2], resonance: p[i + 3])
        phaserWet = GSInsertGain.levelGain(p[i + 4])
        gain = GSInsertGain.levelGain(p[19]) * GSInsertGain.stageGain
        if type == 0x0406 { updateRhodes() } else { updateKeyboard() }
    }

    private func updateRhodes() {
        enhance = Double(max(1, p[0])) / 16 * GSInsertGain.levelGain(p[1])
        let pre = GSInsertGain.preDelay(p[9]) * 32, swing = GSInsertGain.modulationDepth(p[11]) * 32
        a.set(base: pre, depth: swing, empty: line.frame == 0, frame: line.frame)
        b.set(base: pre, depth: swing, empty: line.frame == 0, frame: line.frame)
        loop.set(base: pre + 1, depth: swing, empty: line.frame == 0, frame: line.frame)
        chorusDelta = 2 * GSInsertGain.rate2(p[10]) / rate
        chorusWet = GSInsertGain.levelGain(p[13])
        feedback = p[7] == 1 ? GSInsertGain.feedbackGain(p[12]) : 0
        if p[8] >= 120 {
            tone.set(Self.full, 0, 0)
        } else {
            // Quantize the low pass at 32 kHz before converting to the host rate.
            let cut = SIMD16<Double>(250, 315, 400, 500, 630, 800, 1000, 1250,
                                     1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000)
            let k = tan(.pi * cut[p[8] >> 3] / 32_000), c = (1 - k) / (1 + k)
            let pole = (128 * c).rounded()
            let corner = atan((128 - pole) / (128 + pole)) * 32_000 / .pi
            let t = tan(.pi * min(corner, rate * 0.49) / rate)
            let g = 2 * (64 * (1 - c)).rounded() / (128 - pole)
            let coeff = g * t / (1 + t)
            tone.set(coeff, coeff, (1 - t) / (1 + t))
        }
        tremoloDelta = 2 * GSInsertGain.rate2(p[16]) / rate
        depth = GSInsertGain.levelGain(p[17])
        rest = floor((127 - 128 * depth) / 2) / 64
    }

    private func updateKeyboard() {
        let hz = 440 * exp2(Double(p[0] - 69) / 12)
        let frequency = min(32_767, floor(hz * 65_536 / 16_000)) * 16_000 / 65_536
        ringDelta = 2 * frequency / rate
        // The first carrier step is one hardware tick, even at fractional host rates.
        if line.frame == 0 { ringPhase = -(1 - step) * 2 * frequency / rate }
        ringDry = GSInsertGain.balanceDry(p[1]); ringWet = GSInsertGain.balanceWet(p[1])
        let lo = tan(.pi * min(rate * 0.49, 224.5) / rate), hi = tan(.pi * min(rate * 0.49, 3969) / rate)
        let low = Double(max(-12, min(12, p[2] - 64))), high = Double(max(-12, min(12, p[6] - 64)))
        left.setShelves(lo, low, hi, high); right.setShelves(lo, low, hi, high)
        midL.set(p[3] >> 3, p[4], p[5], rate); midR.set(p[3] >> 3, p[4], p[5], rate)
        let speeds = SIMD8<Double>(8, 6, 4, 3, 2, 0, 0, 0)
        let width = 16_384 / speeds[p[9]]
        let cents = (p[7] - 64) * 100 + (min(114, max(14, p[8])) - 64) * 2
        pitchDelta = (1 - exp2(Double(min(1200, max(-2400, cents))) / 1200)) / (width * step)
        a.set(base: 0, depth: width, empty: line.frame == 0, frame: line.frame)
        b.set(base: 0, depth: width, empty: line.frame == 0, frame: line.frame)
        pitchDry = GSInsertGain.balanceDry(p[10])
        pitchWet = GSInsertGain.balanceWet(p[10]) * GSInsertGain.panLeft(64)
        delay.update(p[16], p[17], p[18])
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        var l = inputLag.process(Double(left)) * Self.full, r = Double(right) * Self.full
        if type == 0x0406 {
            l = self.left.enhance(l, enhance); r = self.right.enhance(r, enhance)
        } else {
            ringPhase += ringDelta
            if ringPhase >= 1 { ringPhase -= 2 }
            let carrier = 4 * ringPhase * (1 - abs(ringPhase))
            let mix = ringDry + ringWet * carrier
            l = midL.process(self.left.shelves(l * mix))
            let dry = self.right.shelves(r * mix)
            r = midR.process(dry)
            // Until the first mid-band edit only the right band-pass contribution is quadrupled.
            if presetBand { r = dry + 4 * (r - dry) }
            let shifted = pitchWet * pitch(0.5 * (l + r) * Self.full)
            l = pitchDry * l + shifted; r = pitchDry * r + shifted
        }
        phaser.step()
        let phased = phaserWet * phaser.process(0, 0.5 * (l + r) * Self.full)
        l += phased; r += phased
        if type == 0x0406 { (l, r) = chorusAndTremolo(l, r) }
        else { (l, r) = delay.process(l, r) }
        return (Float(l * gain), Float(outputLag.process(r * gain)))
    }

    private func pitch(_ x: Double) -> Double {
        pitchPhase += pitchDelta
        pitchPhase -= floor(pitchPhase)
        line.write(lineDC.process(x))
        let other = pitchPhase < 0.5 ? pitchPhase + 0.5 : pitchPhase - 0.5
        let weight = 1 - abs(2 * pitchPhase - 1)
        return weight * a.read(line, position: pitchPhase, step: step)
            + (1 - weight) * b.read(line, position: other, step: step)
    }

    private func chorusAndTremolo(_ l: Double, _ r: Double) -> (Double, Double) {
        chorusPhase += chorusDelta
        if chorusPhase >= 1 { chorusPhase -= 2 }
        let flanger = p[7] == 1
        var other = chorusPhase + (flanger ? 0 : 1)
        if other >= 1 { other -= 2 }
        triangle += SIMD2(abs(chorusPhase), abs(other)) - triangle
        let pos = flanger ? triangle * triangle : triangle
        var x = 0.5 * (l + r) * Self.full
        if feedback != 0 {
            x += feedback * loop.read(line, position: pos.x, step: step, offset: 1, bandLimited: true)
        }
        line.write(tone.process(lineDC.process(x)))
        let outL = dcL.process(Self.full * l + chorusWet * a.read(line, position: pos.x, step: step))
        let outR = dcR.process(Self.full * r + chorusWet * b.read(line, position: pos.y, step: step))

        // Keep the oscillator and smoother running while the tremolo is switched off.
        tremoloPhase += tremoloDelta
        if tremoloPhase >= 1 { tremoloPhase -= 2 }
        let wave: Double = switch p[15] {
        case 0: 2 * abs(tremoloPhase) - 1
        case 1: tremoloPhase >= 0 ? 1 : -1
        case 2: 4 * tremoloPhase * (1 - abs(tremoloPhase))
        case 3: tremoloPhase
        default: -tremoloPhase
        }
        smoothed += smoothing * (wave - smoothed)
        guard p[18] == 1 else { return (outL, outR) }
        let up = 0.5 + 0.5 * smoothed
        return (outL * (depth * up + rest), outR * (depth * (p[14] == 1 ? 1 - up : up) + rest))
    }
}
