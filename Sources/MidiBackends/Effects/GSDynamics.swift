// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Modified for Retro Music Player: single-frame Swift rendering, shared storage
// and separate patch selection/audio reset. Adapted from spessasus/spessasynth_core
// https://github.com/spessasus/spessasynth_core/tree/4a6935c3fedc48eb47b378d462e4bd26529c7779/src/synthesizer/audio_engine/effects/gs/implementation/dsp
// effects/{compressor,limiter,dynamics_effect}, blocks/{dynamics,mono_mix,mono_pan,shelf_eq}, glue.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Foundation

/// SC-88Pro #14 Compressor and #15 Limiter (pp. 62–63). Mono detector → EQ → pan.
/// Configure off the audio thread; both programs use the same lookahead storage.
final class GSDynamics {
    private var type: UInt16 = 0
    private var rate = 48_000.0, step = 0.0, smoothing = 0.0
    private var inputLag = GSOutputLag(), averageLag = GSOutputLag(), outputLag = GSOutputLag()
    private var dc = GSFirstOrder(), low = GSFirstOrder(), high = GSFirstOrder()
    private var line = [Float]()
    private var head = 0, lookahead = 0
    private var gain = 1e-5, envelope = 1e-5
    private var detector = 0.0, postGain = 1.0
    private var recovery = 0.0, release = 1.0
    private var slopes = SIMD3<Double>.zero, offsets = SIMD3<Double>.zero
    private var pan = 64, level = 0
    private var gainL = 0.0, gainR = 0.0

    func configure(sampleRate: Double) {
        precondition(sampleRate.isFinite && sampleRate > 0)
        rate = sampleRate
        step = 32_000 / rate
        smoothing = 1 - pow(0.671875, step)
        inputLag = GSOutputLag(delay: rate / 32_000)
        averageLag = GSOutputLag(delay: rate / 32_000)
        outputLag = GSOutputLag(delay: rate / 32_000)
        dc.highPass(warp(19.88))
        line = [Float](repeating: 0, count: Int((0.00375 * rate).rounded()) + 1)
        setType(type)
    }

    /// Clear audio history and restart the fade-in without losing parameter edits.
    func reset() {
        inputLag.clear()
        averageLag.clear()
        outputLag.clear()
        dc.clear()
        low.clear()
        high.clear()
        head = 0
        for i in line.indices { line[i] = 0 }
        gain = 1e-5
        envelope = 1e-5
    }

    func setType(_ type: UInt16) {
        self.type = type
        reset()
        guard type == 0x0130 || type == 0x0131 else { return }
        let compressor = type == 0x0130
        lookahead = Int(((compressor ? 0.001 : 0.00375) * rate).rounded())
        setParameter(0, value: compressor ? 72 : 85)
        setParameter(1, value: compressor ? 100 : 3)
        setParameter(2, value: compressor ? 0 : 16)
        if !compressor { setParameter(3, value: 0) }
        setParameter(16, value: 64)
        setParameter(17, value: 64)
        pan = 64
        level = compressor ? 104 : 127
        updatePan()
    }

    /// Zero-based DT1 bytes. Follow the actual parameter order, not the upstream
    /// names: the manual's Attack sets recovery and Sustain sets makeup gain.
    func setParameter(_ index: Int, value: UInt8) {
        guard value <= 127 else { return }
        let v = Double(value)
        let post: InlineArray<4, Double> = [1, 2, 4, 127.0 / 16]
        switch index {
        case 0 where type == 0x0130: recovery = pow(2, 7.5583 + v / 27.33) / 2097.15 / rate
        case 0: detector = 4 * pow(2, -10 * v / 127)
        case 1 where type == 0x0130: detector = 4 * pow(2, -10 * (127 - v) / 127)
        case 1 where value <= 3: setRatio(Int(value))
        case 2 where type == 0x0131:
            let word = pow(2, 14.975 - v / 21.16) / 32_768
            let seconds = 1 / (32_000 * 4.9828e-4 * word)
            release = exp(1 / (seconds * rate))
        case 2 where value <= 3: postGain = post[Int(value)]
        case 3 where type == 0x0131 && value <= 3: postGain = post[Int(value)] * 127 / 128
        case 16: low.lowShelf(warp(224.5), dB: max(-12, min(12, v - 64)))
        case 17: high.highShelf(warp(3969), dB: max(-12, min(12, v - 64)))
        case 18:
            pan = Int(value)
            updatePan()
        case 19:
            level = Int(value)
            updatePan()
        default: break
        }
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        guard (type == 0x0130 || type == 0x0131), !line.isEmpty else { return (left, right) }
        let l = inputLag.process(clip(Double(left), 64.0 / 127))
        let r = clip(Double(right), 64.0 / 127)
        let wet = processMono(0.5 * (l + r) * (127.0 / 256 * 127 / 128))
        let y = high.process(low.process(wet))
        return (Float(clip(y * gainL, 127.0 / 256)), Float(clip(outputLag.process(y * gainR), 127.0 / 256)))
    }

    /// Multi programs supply a mono input and continuous post gain, without the
    /// standalone EQ and output clipping. Bass uses 50 ticks instead of 32.
    func setMultiCompressor(attack: UInt8, sustain: UInt8, level: UInt8, bass: Bool) {
        if type != 0x0130 { setType(0x0130) }
        lookahead = Int(((bass ? 50.0 : 32) / 32_000 * rate).rounded())
        setParameter(0, value: attack)
        setParameter(1, value: sustain)
        postGain = 2 * GSInsertGain.levelGain(Int(level))
    }

    func processMono(_ input: Double) -> Double {
        let x = dc.process(input)
        // The detector sees the current Double input; the delayed audio is Float32.
        line[head] = Float(x)
        head = head == lookahead ? 0 : head + 1
        let over = 3.96875 * min(detector * abs(gain * x), 1) - 519.0 / 65_536
        if over >= 0 {
            gain *= pow(1 - min(over, 1), step)
        } else if type == 0x0130 {
            gain = min(1, gain + recovery)
        } else {
            gain = min(1, gain * release + 1.34e-7 * step)
        }

        let wet: Double
        if type == 0x0130 {
            let compressed = clip(clip(4 * apply(gain)) * detector)
            let averaged = clip(2 * (averageLag.process(compressed) + compressed))
            wet = clip(averaged * postGain)
        } else {
            let segment = gain < 0.01 ? 0 : gain < 0.1 ? 1 : 2
            wet = clip(apply(slopes[segment] * gain + offsets[segment]) * postGain)
        }
        return wet
    }

    private func apply(_ target: Double) -> Double {
        envelope += smoothing * (target - envelope)
        return Double(line[head]) * envelope
    }

    // Limiter: the first segment has a measured floor, the other two are
    // chords of gain^e between 0.01, 0.1 and 1.
    private func setRatio(_ index: Int) {
        let firstSlope: InlineArray<4, Double> = [15.26, 7.5402, 2.8669, 1]
        let firstOffset: InlineArray<4, Double> = [0.1624, 0.024, 0.002747, 0]
        let exponent = Double(index + 1) / 4
        let a = pow(0.01, exponent), b = pow(0.1, exponent)
        slopes = SIMD3(firstSlope[index], (b - a) / 0.09, (1 - b) / 0.9)
        offsets = SIMD3(firstOffset[index], a - slopes[1] * 0.01, b - slopes[2] * 0.1)
    }

    private func updatePan() {
        let output = GSInsertGain.stageGain / (127.0 / 256)
        let scale = GSInsertGain.levelGain(level) * output * 127 / 128
        gainL = GSInsertGain.panLeft(pan) * scale
        gainR = GSInsertGain.panRight(pan) * scale
    }

    private func warp(_ hz: Double) -> Double {
        tan(.pi * min(hz, rate * 0.49) / rate)
    }

    private func clip(_ x: Double, _ limit: Double = 1) -> Double {
        max(-limit, min(limit, x))
    }
}
