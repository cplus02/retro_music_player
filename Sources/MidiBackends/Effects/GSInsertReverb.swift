// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Swift adaptation of spessasus/spessasynth_core 4a6935c3, GS DSP
// blocks/{reverb,gate_reverb}, effects/{reverb,gate_reverb,reverb_effect} and conversion.ts.

import Foundation

/// GS 01 55 and 01 56. Line 0 holds the pre-delay or the gate's tapped output.
/// Lines 1...3 diffuse the input; 4...7 and 8...11 are the two feedback tanks.
/// The gate uses line 4 for a fourth diffuser instead of feeding the tanks.
final class GSInsertReverb {
    private var lines = InlineArray<12, GSGridLine>(repeating: GSGridLine())
    private var stages = InlineArray<12, GSGrid>(repeating: GSGrid())
    private var outputs = InlineArray<8, GSGrid>(repeating: GSGrid())
    private var taps = InlineArray<24, GSFadedGrid>(repeating: GSFadedGrid())
    private var weights = InlineArray<24, Double>(repeating: 0)
    private var lengths = SIMD16<Double>.zero
    private var sources = SIMD8<Int>.zero, delays = SIMD8<Double>.zero
    private var lag = GSOutputLag(), output = GSStereoOutput()
    private var dc = GSFirstOrder(), inputLP = GSFirstOrder()
    private var dampL = GSFirstOrder(), dampR = GSFirstOrder()
    private var step = 1.0, inputGain = 0.0, feedback = 0.0, level = 0.0
    private var gate = false
    private var p = SIMD32<UInt8>.zero

    func configure(sampleRate: Double) {
        step = sampleRate / 32_000
        let longest = SIMD16<Double>(19316,917,377,216,993,1913,813,3338,1228,2948,1545,2248,0,0,0,0)
        for i in 0..<12 { lines[i].configure(rate: sampleRate, seconds: longest[i] / 32_000) }
        lag = GSOutputLag(delay: step)
        dc.highPass(tan(.pi * 19.88 / sampleRate))
        output.configure(sampleRate: sampleRate)
        setType(0x0155)
    }

    func reset() {
        for i in 0..<12 { lines[i].frame = 0 }
        stages = .init(repeating: GSGrid())
        outputs = .init(repeating: GSGrid())
        lag.clear(); output.clear(); dc.clear(); inputLP.clear(); dampL.clear(); dampR.clear()
        update()
    }

    func setType(_ type: UInt16) {
        gate = type == 0x0156
        p = .zero
        p.lowHalf = gate ? SIMD16(0,5,12,0,0,0,0,0,0,0,0,0,0,0,0,42)
                         : SIMD16(3,112,120,104,0,0,0,0,0,0,0,0,0,0,0,64)
        p[16] = 64; p[17] = gate ? 61 : 64; p[19] = gate ? 112 : 127
        reset()
    }

    func setParameter(_ index: Int, value: UInt8) {
        guard (0..<20).contains(index), value <= 127 else { return }
        if index == 0 {
            guard value <= (gate ? 3 : 5) else { return }
            if !gate && value >> 1 != p[0] >> 1 {
                stages = .init(repeating: GSGrid())
                outputs = .init(repeating: GSGrid())
            }
        }
        p[index] = value
        update()
    }

    private func update() {
        let pre = GSInsertGain.preDelay(Int(p[1])) * 32
        if gate { placeGate(pre) } else { placeReverb(pre) }
        level = GSInsertGain.levelGain(Int(p[19])) * GSInsertGain.stageGain
        output.set(balance: Int(p[15]), low: Int(p[16]), high: Int(p[17]), gain: 1)
    }

    private func placeGate(_ pre: Double) {
        lengths = SIMD16(0,917,377,110,76,0,0,0,0,0,0,0,0,0,0,0)
        let left: InlineArray<12, Double> = [0.000212,0.142675,0.237933,0.291515,0.377206,0.450139,
                                             0.52711,0.618966,0.664044,0.780565,0.88433,1]
        let right: InlineArray<12, Double> = [0.000212,0.149053,0.236019,0.302147,0.3570062,0.448864,
                                              0.538167,0.614715,0.66362,0.789071,0.882628,1]
        let reverse: InlineArray<12, Double> = [4,5,7,10,14,19,24,30,37,45,54,64]
        let sweep: InlineArray<12, Double> = [0,11,23,34,46,58,69,81,93,104,116,127]
        let duration = 160 * Double(min(p[2], 99) + 1)
        let empty = lines[0].frame == 0
        for i in 0..<12 {
            let a = max(0, pre + (left[i] * duration).rounded() - 1)
            let b = pre + 116 + (right[i] * duration).rounded()
            taps[i].set(base: a, empty: empty)
            taps[i + 12].set(base: b, empty: empty)
            let j = p[0] == 2 ? i : 11 - i
            let gain = p[0] == 0 ? 64 : reverse[i]
            weights[i] = (p[0] < 2 ? gain : sweep[j]) / 128
            weights[i + 12] = (p[0] < 2 ? gain : sweep[11 - j]) / 128
        }
    }

    private func placeReverb(_ pre: Double) {
        // Slot zero holds the diffuser's plain delay, folded into the pre-delay.
        let character = p[0] >> 1
        switch character {
        case 0: // Room: the taps on diffuser 3 precede its one-tick delay.
            lengths = SIMD16(1,323,238,142,245,826,505,1694,266,894,466,1564,0,0,0,0)
            sources = SIMD8(3,7,9,11,3,7,9,11)
            delays = SIMD8(141,941,149,260,141,282,496,868)
        case 1: // Stage
            lengths = SIMD16(76,917,377,110,665,1913,813,2339,742,2136,781,2248,0,0,0,0)
            sources = SIMD8(5,7,9,11,5,7,9,11)
            delays = SIMD8(477,584,533,561,1549,1894,1729,1820)
        default: // Hall
            lengths = SIMD16(1351,523,339,216,993,1536,635,3338,1228,2948,1545,1352,0,0,0,0)
            sources = SIMD8(5,7,10,11,6,7,11,11)
            delays = SIMD8(1106,2314,777,1721,205,2969,1403,983)
        }
        taps[0].set(base: 1 + pre + lengths[0], empty: lines[0].frame == 0)
        inputGain = (character == 1 ? 0.25 : 0.125) * (127.0 / 128) * (127.0 / 128)
        feedback = Double(0x5f00 * Int(p[2]) / 127) / 32_768
        if p[0] & 1 == 1 {
            inputLP.bypass()
        } else {
            let pole = character == 2 ? 0.5489501953125 : 0.617919921875
            let gain = (1 - pole) / (1 + pole)
            inputLP.analog(gain, 1 / step, gain / step)
        }
        if p[3] >= 120 {
            dampL.bypass(); dampR.bypass()
        } else {
            let hz = SIMD16<Double>(315,400,500,630,800,1000,1250,1600,2000,2500,3150,4000,5000,6300,8000,0)
            let k = 2 - cos(2 * .pi * hz[Int(p[3]) >> 3] / 32_000)
            let pole = k - sqrt(k * k - 1)
            let gain = (1 - pole) / (1 + pole)
            dampL.analog(gain, 1 / step, gain / step)
            dampR.analog(gain, 1 / step, gain / step)
        }
    }

    // Stages read before writing: subtract one host frame, not one 32 kHz tick.
    private func before(_ index: Int) -> Double {
        stages[index].read(lines[index], position: lengths[index], step: step, offset: 1)
    }

    private func diffuse(_ input: Double, count: Int, gain: Double) -> Double {
        var v = input
        for i in 1...count {
            let d = before(i)
            let w = v - gain * d
            lines[i].write(w)
            v = d + gain * w
        }
        return v
    }

    private func tank(_ start: Int, input: Double) {
        let a = before(start), mid = before(start + 1), b = before(start + 2)
        let x = input - 0.5 * a, y = mid - 0.5 * b
        lines[start].write(x)
        lines[start + 1].write(a + 0.5 * x)
        lines[start + 2].write(y)
        lines[start + 3].write(b + 0.5 * y)
    }

    private func reverb(_ x: Double) -> SIMD2<Double> {
        lines[0].write(inputGain * inputLP.process(x))
        let v = diffuse(taps[0].read(lines[0], step: step), count: 3, gain: 0.5)
        tank(4, input: feedback * dampL.process(before(7)) + v)
        tank(8, input: feedback * dampR.process(before(11)) + v)
        var sum = SIMD2<Double>.zero
        for i in 0..<8 {
            let delay = delays[i] - (i < 4 ? 1 : 0)
            sum[i / 4] += outputs[i].read(lines[sources[i]], position: delay, step: step)
        }
        return sum
    }

    private func gated(_ x: Double) -> SIMD2<Double> {
        let v = diffuse(x, count: 4, gain: 77.0 / 128)
        lines[0].write(v)
        var sum = SIMD2<Double>.zero
        for i in 0..<24 {
            sum[i / 12] += weights[i] * taps[i].read(lines[0], step: step, bandLimited: true)
        }
        return sum * (127.0 / 128)
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        let l = Double(left), r = Double(right)
        let x = dc.process(0.5 * (lag.process(l) + r))
        let wet = gate ? gated(x) : reverb(x)
        // Unlike the other inserts the level is applied before the shelving EQ.
        let y = output.process(level * l, level * wet.x, level * r, level * wet.y)
        return (Float(y.left), Float(y.right))
    }
}
