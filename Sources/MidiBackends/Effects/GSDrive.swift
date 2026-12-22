// SPDX-License-Identifier: Apache-2.0
// Copyright © 2026 Spessasus
// Modified for Retro Music Player: Swift port, single-frame rendering, preallocated
// histories, and separate patch selection and audio reset. Adapted from
// https://github.com/spessasus/spessasynth_core/tree/4a6935c3fedc48eb47b378d462e4bd26529c7779/src/synthesizer/audio_engine/effects
// gs/implementation/dsp (drive_effect, overdrive, distortion, drive, amp_simulator,
// mono_mix, mono_pan, output_lag, shelf_eq, glue) and dsp (filters, delay, oversampler).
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

/// SC-88Pro pp. 58–59. Mono drive → guitar amp → shelves → pan, replacing the input.
/// Configure off the render thread. Only configure allocates the delay storage.
final class GSDrive {
    private var rate = 48_000.0
    private var type: UInt16 = 0
    private var inputLag = Lag(), outputLag = Lag()
    private var dc = FirstOrder(), pre1 = FirstOrder(), pre2 = FirstOrder(), pre3 = FirstOrder()
    private var post = FirstOrder(), peak = Section()
    enum Preset { case overdrive, distortion, highPassDistortion, bassOverdrive, bassDistortion, rotary, humanizer }
    private var preset = Preset.overdrive
    private var bassPre = Section(), bassPost = Section()
    private(set) var blockedInput = 0.0
    private var drive = 0.0, compensation = 0.0
    private var input = InlineArray<16, Double>(repeating: 0)
    private var doubled = InlineArray<31, Double>(repeating: 0)

    private var ampOn = true
    private var ampShelf = FirstOrder(), highPass = Section(), cabinet = Section(), lowPass = Section()
    private var ampGain = 0.0, echoGain = 0.0
    private var echo = [Float]()
    private var head = 0
    private var fraction = 0.0
    private var low = FirstOrder(), high = FirstOrder()
    private var pan = 64, level = 0
    private var gainL = 0.0, gainR = 0.0

    func configure(sampleRate: Double) {
        precondition(sampleRate.isFinite && sampleRate > 0)
        rate = sampleRate
        inputLag = Lag(delay: rate / 32_000)
        outputLag = Lag(delay: rate / 32_000)
        // 3 Stack cabinet: linear interpolation at 27 hardware samples.
        let delay = (27.0 / 32_000) * rate
        echo = [Float](repeating: 0, count: Int(delay) + 2)
        fraction = delay - floor(delay)
        setType(type)
    }

    /// Clear tails but retain the current patch, including parameter overrides.
    func reset() {
        inputLag.clear()
        outputLag.clear()
        dc.clear()
        pre1.clear()
        pre2.clear()
        pre3.clear()
        post.clear()
        peak.clear()
        bassPre.clear(); bassPost.clear(); blockedInput = 0
        input = .init(repeating: 0)
        doubled = .init(repeating: 0)
        ampShelf.clear()
        highPass.clear()
        cabinet.clear()
        lowPass.clear()
        head = 0
        for i in echo.indices { echo[i] = 0 }
        low.clear()
        high.clear()
    }

    /// Even reselecting the current type restores its factory settings.
    func setType(_ type: UInt16) {
        self.type = type
        reset()
        guard type == 0x0110 || type == 0x0111 else { return }
        resetMultiSections()
        let od = type == 0x0110
        setPreset(od ? .overdrive : .distortion)
        setDrive(od ? 48 : 76)
        setAmp(od ? 1 : 3)
        ampOn = true
        low.lowShelf(warp(224.5), dB: 0)
        high.highShelf(warp(3969), dB: od ? 0 : -8)
        pan = 64
        level = od ? 96 : 84
        updatePan()
    }

    /// Zero-based GS bytes. Ignore invalid switch/model values; shelf gains saturate.
    func setParameter(_ index: Int, value: UInt8) {
        guard value <= 127 else { return }
        let v = Int(value)
        switch index {
        case 0: setDrive(v)
        case 1 where v <= 3: setAmp(v)
        case 2 where v <= 1: ampOn = v == 1
        case 16: low.lowShelf(warp(224.5), dB: Double(max(-12, min(12, v - 64))))
        case 17: high.highShelf(warp(3969), dB: Double(max(-12, min(12, v - 64))))
        case 18:
            pan = v
            updatePan()
        case 19:
            level = v
            updatePan()
        default: break
        }
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        guard (type == 0x0110 || type == 0x0111), !echo.isEmpty else { return (left, right) }
        let mono = 0.5 * (inputLag.process(Double(left)) + Double(right))
        let driven = processDrive(mono * (127.0 / 256 * 127 / 128))
        let amp = processAmp(driven)
        let wet = ampOn ? amp : driven
        let out = high.process(low.process(wet))
        return (Float(out * gainL), Float(outputLag.process(out * gainR)))
    }

    private func warp(_ hz: Double) -> Double {
        tan(.pi * min(hz, rate * 0.49) / rate)
    }

    /// A bypassed section still integrates at its previous poles. Discard those
    /// designs when selecting a different program, before loading its preset.
    func resetMultiSections() {
        peak = Section(); cabinet = Section()
        bassPre = Section(); bassPost = Section()
    }

    // Multi programs place EQ, switches or other stages between drive and amp.
    func setPreset(_ preset: Preset) {
        self.preset = preset
        dc.highPass(warp(19.88))
        pre1.bypass(); pre2.bypass(); pre3.bypass(); post.bypass(); peak.bypass()
        switch preset {
        case .overdrive:
            pre1.highPass(warp(328.5)); pre2.highPass(warp(202.9)); pre3.lowPass(warp(2368))
            post.highShelf(warp(1002), dB: -10.08)
        case .distortion, .highPassDistortion:
            if preset == .distortion { pre1.analog(1.0083, warp(-84.12), warp(678.1)) }
            else { pre1.highPass(warp(678.1)) }
            pre3.lowPass(warp(1548))
            post.highShelf(warp(202.9), dB: -6.06)
            let w = warp(1063.9)
            peak.poleZero(w, pow(10.0, -6.02 / 20) * 0.53, w, 0.53)
        case .bassOverdrive:
            pre1.analog(1.00405, 0, warp(370.98))
            post.analog(0.101215, warp(3519.8), warp(370.98))
        case .bassDistortion:
            pre1.analog(0.991736, 0, warp(588.61))
            post.analog(2.01093, warp(1968.04), warp(3866.21))
            let w = warp(1417.1), pre = warp(2109.7)
            peak.poleZero(w, pow(10.0, -6.0206 / 20) * 1.19024, w, 1.19024)
            bassPre.design(pre, 0.735465, 0, 0, 0.941176 * pre * pre)
            bassPost.poleZero(warp(28.1846), 0.782248, warp(48.8166), 0.135549)
        case .humanizer, .rotary: break
        }
    }

    func setDrive(_ value: Int) {
        let d = max(1, value)
        let scale: Double, postScale: Double, step: Double
        switch preset {
        case .overdrive, .distortion:
            let steps: InlineArray<7, Double> = [58, 58, 29, 21, 17, 15, 14]
            scale = preset == .overdrive ? 8 * 0.99602 * 0.97959 : 32 * 127 / 128.0
            postScale = preset == .overdrive ? 127.0 / 128 : 1
            step = steps[min(6, d)]
        case .highPassDistortion:
            let steps: InlineArray<6, Double> = [35, 35, 22, 19, 18, 17]
            scale = 32 * 127 / 128.0; postScale = 1; step = steps[min(5, d)]
        case .bassOverdrive:
            let steps: InlineArray<8, Double> = [79, 79, 41, 30, 25, 22, 21, 20]
            scale = 8 * 127 / 128.0; postScale = 127.0 / 256; step = steps[min(7, d)]
        case .bassDistortion:
            let steps: InlineArray<5, Double> = [16, 16, 10, 9, 8]
            scale = 32; postScale = 127.0 / 256; step = steps[min(4, d)]
        case .humanizer, .rotary:
            let steps: InlineArray<11, Double> = [77, 77, 38, 25, 19, 16, 14, 13, 12, 11, 10]
            scale = 2; postScale = preset == .rotary ? 0.5 : 127.0 / 128; step = steps[min(10, d)]
        }
        drive = scale * Double(d)
        compensation = step / 128 * postScale
    }

    func processDrive(_ sample: Double) -> Double {
        blockedInput = dc.process(sample)
        var y = pre3.process(pre2.process(pre1.process(blockedInput)))
        if preset == .bassDistortion { y = bassPre.process(y) }
        y *= drive
        let clipped = rate < 32_000 ? oversample(y) : Self.shape(y)
        let driven = peak.process(post.process(clipped))
        return (preset == .bassDistortion ? bassPost.process(driven) : driven) * compensation
    }

    func processAmp(_ driven: Double) -> Double {
        let amp = lowPass.process(cabinet.process(highPass.process(ampShelf.process(driven))))
        echo[head] = Float(amp)
        head = head + 1 == echo.count ? 0 : head + 1
        let a = Double(echo[head + 1 == echo.count ? 0 : head + 1])
        let delayed = a + (Double(echo[head]) - a) * fraction
        return ampGain * amp + echoGain * delayed
    }

    private static func shape(_ x: Double) -> Double {
        let c = min(1, max(-1, x))
        return c * (0.875 - 0.5 * max(0, 0.9921875 * abs(c) - 0.25))
    }

    // Below 32 kHz only, run the clipper at 2×. Fixed 31-tap Kaiser (β=8) halfband.
    private static let taps: InlineArray<31, Double> = [
        -0.00004963152495408814, 2.0072216344603512e-19, 0.0006422753305175167,
        -1.0390684138943796e-18, -0.0027345321247929633, 2.9628190892547732e-18,
        0.00802059006165753, -6.19794976429248e-18, -0.01922827575230941,
        1.0457498125553394e-17, 0.041538082521095525, -1.487051941134337e-17,
        -0.09122783426324645, 1.8231727828127457e-17, 0.31305591182666465,
        0.5, 0.31305591182666465, 1.8231727828127457e-17,
        -0.09122783426324645, -1.487051941134337e-17, 0.041538082521095525,
        1.0457498125553394e-17, -0.01922827575230941, -6.19794976429248e-18,
        0.00802059006165753, 2.9628190892547732e-18, -0.0027345321247929633,
        -1.0390684138943796e-18, 0.0006422753305175167, 2.0072216344603512e-19,
        -0.00004963152495408814,
    ]

    private func oversample(_ x: Double) -> Double {
        for i in (1..<16).reversed() { input[i] = input[i - 1] }
        input[0] = x
        var even = 0.0, odd = 0.0
        for i in 0..<15 {
            even += Self.taps[2 * i] * input[i]
            odd += Self.taps[2 * i + 1] * input[i]
        }
        even += Self.taps[30] * input[15]
        for i in (2..<31).reversed() { doubled[i] = doubled[i - 2] }
        doubled[1] = Self.shape(2 * even)
        doubled[0] = Self.shape(2 * odd)
        var sum = 0.0
        for i in 0..<31 { sum += Self.taps[i] * doubled[i] }
        return sum
    }

    func setAmp(_ model: Int) {
        let q = 128.0 / 85
        if model == 1 || model == 2 { ampShelf.bypass() }
        echoGain = 0
        switch model {
        case 0:  // Small
            ampShelf.lowShelf(warp(995), dB: -6)
            highPass.chamberlin(200, q, high: true, warp: warp)
            cabinet.poleZero(warp(499.4), 2, warp(499.1), 1)
            lowPass.chamberlin(4000, q, high: false, warp: warp)
            ampGain = 0.565
        case 1:  // Built-In
            highPass.chamberlin(100, 128.0 / 127, high: true, warp: warp)
            cabinet.poleZero(warp(395.7), 0.4946, warp(395.3), 1.5645)
            lowPass.chamberlin(4000, 128.0 / 127, high: false, warp: warp)
            ampGain = 1.7543
        case 2:  // 2 Stack
            highPass.chamberlin(100, q, high: true, warp: warp)
            cabinet.bypass()
            lowPass.chamberlin(3500, q, high: false, warp: warp)
            ampGain = 1.0749
        default:  // 3 Stack
            ampShelf.lowShelf(warp(1390), dB: -6)
            highPass.chamberlin(100, 2, high: true, warp: warp)
            cabinet.poleZero(warp(94.94), 2.575, warp(109.1), 1.85)
            lowPass.chamberlin(4000, q, high: false, warp: warp)
            ampGain = 1.3038
            echoGain = 0.4648
        }
    }

    private func updatePan() {
        let gain = GSInsertGain.levelGain(level) * (2.0 * 127 / 128 * 127 / 128)
        gainL = GSInsertGain.panLeft(pan) * gain
        gainR = GSInsertGain.panRight(pan) * gain
    }
}

private extension GSDrive {
    typealias FirstOrder = GSFirstOrder
    typealias Lag = GSOutputLag

    typealias Section = GSSection
}
