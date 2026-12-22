// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Modified for Retro Music Player: native per-frame Swift port with inline stereo
// filter state and separate patch selection and audio reset. Adapted from
// https://github.com/spessasus/spessasynth_core/tree/4a6935c3fedc48eb47b378d462e4bd26529c7779/src/synthesizer/audio_engine/effects
// gs/implementation/dsp (tremolo, auto_pan, tremolo_effect, shelf_eq, conversion,
// glue, hardware) and dsp (lfo, first_order_filter).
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

/// SC-88Pro pp. 61–62: Tremolo (01 25) and Auto Pan (01 26).
/// Both modulate independent stereo inputs; only Auto Pan reverses the right LFO gain.
final class GSTremoloPan {
    private var sampleRate = 48_000.0
    private var type: UInt16 = 0
    private var wave = 0
    private var phase = 0.0, increment = 0.0
    private var smoothed = 0.0, smoothing = 0.0
    private var depth = 0.0, rest = 0.0, gain = 0.0
    private var dcL = GSFirstOrder(), dcR = GSFirstOrder()
    private var lowL = GSFirstOrder(), lowR = GSFirstOrder()
    private var highL = GSFirstOrder(), highR = GSFirstOrder()

    func configure(sampleRate: Double) {
        precondition(sampleRate.isFinite && sampleRate > 0)
        self.sampleRate = sampleRate
        smoothing = 1 - exp(-2 * .pi * 50 / sampleRate)
        dcL.highPass(warp(19.88))
        dcR.highPass(warp(19.88))
        setType(type)
    }

    /// Clear audio history without losing parameter edits.
    func reset() {
        phase = 0
        smoothed = 0
        dcL.clear()
        dcR.clear()
        lowL.clear()
        lowR.clear()
        highL.clear()
        highR.clear()
    }

    func setType(_ type: UInt16) {
        self.type = type
        reset()
        // The two programs share a factory patch, restored even on reselection.
        setParameter(0, value: 1)
        setParameter(1, value: 60)
        setParameter(2, value: 96)
        setParameter(16, value: 64)
        setParameter(17, value: 64)
        setParameter(19, value: 127)
    }

    func setParameter(_ index: Int, value: UInt8) {
        guard value <= 127 else { return }
        let v = Int(value)
        switch index {
        case 0 where v <= 4: wave = v
        case 1:
            // Rate1: 0.05 Hz steps up to 5 Hz, then 0.1 up to 7, then 0.5 up to 10.
            let hz: Double
            switch v {
            case 0...99: hz = Double(v + 1) / 20
            case 100...119: hz = Double(v - 49) / 10
            default: hz = Double(min(20, v - 105)) / 2
            }
            // The 16 kHz hardware clock truncates the 24-bit phase step to an even word.
            let ticks = floor(hz * 8_388_608 / 16_000)
            increment = 2 * (ticks * 16_000 / 8_388_608) / sampleRate
        case 2:
            depth = GSInsertGain.levelGain(v)
            rest = floor((127 - 128 * depth) / 2) / 64
        case 16:
            let dB = Double(max(-12, min(12, v - 64)))
            lowL.lowShelf(warp(224.5), dB: dB)
            lowR.lowShelf(warp(224.5), dB: dB)
        case 17:
            let dB = Double(max(-12, min(12, v - 64)))
            highL.highShelf(warp(3969), dB: dB)
            highR.highShelf(warp(3969), dB: dB)
        case 19:
            gain = GSInsertGain.levelGain(v) * GSInsertGain.stageGain * (127.0 / 128) * (127.0 / 128)
        default: break
        }
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        guard type == 0x0125 || type == 0x0126 else { return (left, right) }
        phase += increment
        if phase >= 1 { phase -= 2 }
        let w: Double
        switch wave {
        case 0: w = 2 * abs(phase) - 1
        case 1: w = phase >= 0 ? 1 : -1
        case 2: w = 4 * phase * (1 - abs(phase))  // Sound Canvas parabolic sine
        case 3: w = phase
        default: w = -phase
        }
        smoothed += smoothing * (w - smoothed)
        let up = 0.5 + 0.5 * smoothed
        let gainL = depth * up + rest
        let gainR = type == 0x0126 ? depth * (1 - up) + rest : gainL
        let l = dcL.process(Double(left)) * gainL
        let r = dcR.process(Double(right)) * gainR
        return (Float(highL.process(lowL.process(l)) * gain), Float(highR.process(lowR.process(r)) * gain))
    }

    private func warp(_ hz: Double) -> Double {
        tan(.pi * min(hz, sampleRate * 0.49) / sampleRate)
    }
}
