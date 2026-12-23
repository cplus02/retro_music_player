// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// GS system chorus. The owner supplies the summed CC93 sends and applies
/// the return level separately. Configure off the render thread.
/// DSP calibrated against spessasus/spessasynth_core 4a6935c3 (Apache-2.0),
/// DefaultGSChorus, SendInput and FirstOrderFilter. No upstream code linked.
final class GSChorusUnit {
    private var ring: UnsafeMutableBufferPointer<Float>?
    private var head = 0
    private var sampleRate = 48_000.0
    private var macro: UInt8?
    private var phase = 0.0
    private var phaseStep = 0.0
    private var delayFrames = 0.0
    private var sweepFrames = 0.0
    private var feedbackGain = 0.0
    private var previousLeft = 0.0

    // Input DC blocker followed by the optional GS pre-LPF.
    private var highB = 1.0, highA = 0.0
    private var lowB0 = 1.0, lowB1 = 0.0, lowA = 0.0
    private var previousInput = 0.0, high = 0.0, low = 0.0

    private(set) var maxDelayFrames = 0

    deinit { ring?.deallocate() }

    func configure(sampleRate: Double) {
        precondition(sampleRate.isFinite && sampleRate > 0)
        self.sampleRate = sampleRate
        let t = tan(.pi * min(19.88, 0.49 * sampleRate) / sampleRate)
        highB = 1 / (1 + t)
        highA = (1 - t) / (1 + t)
        // 32 kHz DSP: 6 samples per delay step, 5 per depth step (including zero).
        maxDelayFrames = Int(ceil((127 * 6 + 128 * 5) * sampleRate / 32_000))
        ring?.deallocate()
        ring = .allocate(capacity: maxDelayFrames + 2)
        ring?.initialize(repeating: 0)
        macro = nil
        reset()
    }

    /// Clear tails without discarding the current preset or overrides.
    func reset() {
        ring?.update(repeating: 0)
        head = 0
        phase = 0
        previousLeft = 0
        previousInput = 0
        high = 0
        low = 0
    }

    /// SC-88Pro pp. 53, 195; preset values from SC-8850 p. 83. Conventional
    /// programs 0...3 are enabled by the owner supplying their feedback values.
    func setMacro(
        _ macro: UInt8, rateHz: Float? = nil, depthMs: Float? = nil,
        feedback: UInt8? = nil, delay: UInt8? = nil, preLPF: UInt8? = nil,
        soundCanvas: Bool = false
    ) {
        let feedback = feedback.flatMap { $0 <= 127 ? $0 : nil }
        let delay = delay.flatMap { $0 <= 127 ? $0 : nil }
        let preLPF = preLPF.flatMap { $0 <= 7 ? $0 : nil }
        let custom = feedback != nil || delay != nil || preLPF != nil
        let active = macro <= 7 && (macro >= 4 || custom) ? macro : nil
        if self.macro != active {
            reset()
            self.macro = active
        }
        guard let active else { return }
        let preset: (rate: Int, depth: Int, feedback: UInt8, delay: UInt8)
        switch active {
        case 0: preset = (3, 5, 0, 112)
        case 1: preset = (9, 19, 5, 80)
        case 2: preset = (3, 19, 8, 80)
        case 3: preset = (9, 16, 16, 64)
        case 4: preset = (2, 24, 64, 127)
        case 5: preset = (1, 5, 112, 127)
        case 6: preset = (0, 127, 0, 127)
        default: preset = (0, 127, 80, 127)
        }

        // Recover the 7-bit controls from the mapper's GM2 units. Its depth
        // describes twice the actual excursion, and 0.122 Hz is rounded.
        let rate = rateHz.map { min(127, max(0, ($0 / 0.122).rounded())) } ?? Float(preset.rate)
        let steps = depthMs.map { min(128, max(1, ($0 * 3.2).rounded())) } ?? Float(preset.depth + 1)
        let scale = sampleRate / 32_000
        // The 24-bit phase advances by 64 × rate per hardware sample.
        let hz = Double(rate) * 32_000 / 262_144
        phaseStep = (2 * hz / sampleRate).truncatingRemainder(dividingBy: 2)
        delayFrames = Double(delay ?? preset.delay) * 6 * scale
        sweepFrames = Double(steps) * 5 * scale
        // SC-88Pro GS Short Delay and FB Delay: at zero rate both channels
        // use the long tap (43.8125 ms), including the feedback path.
        if soundCanvas && active >= 6 && rate == 0 && delay == nil && steps == 128 {
            delayFrames += sweepFrames
            sweepFrames = 0
        }
        feedbackGain = Double(feedback ?? preset.feedback) / 128

        // Match the 32 kHz pole B = preLPF / 8 at the host sample rate.
        guard let preLPF, preLPF > 0 else {
            lowB0 = 1
            lowB1 = 0
            lowA = 0
            return
        }
        let pole = Double(preLPF) / 8
        let gain = (1 - pole) / (1 + pole)
        let ratio = 32_000 / sampleRate
        let norm = 1 + gain * ratio
        lowB0 = gain * (1 + ratio) / norm
        lowB1 = gain * (ratio - 1) / norm
        lowA = (1 - gain * ratio) / norm
    }

    /// Mono send, two wet taps. Only the previous left tap feeds back,
    /// bypassing the input filters; a zero delay reads the current write.
    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        guard macro != nil, let ring else { return (0, 0) }
        let input = Double((left + right) * 0.5)
        let lastHigh = high
        let dc = highB * input - highB * previousInput + highA * lastHigh
        previousInput = input
        high = abs(dc) < 1e-30 ? 0 : dc
        let filtered = lowB0 * high + lowB1 * lastHigh + lowA * low
        low = abs(filtered) < 1e-30 ? 0 : filtered
        let sample = Float(low + previousLeft * feedbackGain)
        ring[head] = abs(sample) < Float.leastNormalMagnitude ? 0 : sample

        phase += phaseStep
        if phase >= 1 { phase -= 2 }
        let triangle = abs(phase)
        previousLeft = tap(ring, delay: delayFrames + sweepFrames * triangle)
        let rightTap = tap(ring, delay: delayFrames + sweepFrames * (1 - triangle))
        head += 1
        if head == ring.count { head = 0 }
        return (Float(previousLeft), Float(rightTap))
    }

    private func tap(_ ring: UnsafeMutableBufferPointer<Float>, delay: Double) -> Double {
        let whole = Int(delay)
        var i = head - whole
        if i < 0 { i += ring.count }
        let a = Double(ring[i])
        let b = Double(ring[i == 0 ? ring.count - 1 : i - 1])
        return a + (b - a) * (delay - Double(whole))
    }
}
