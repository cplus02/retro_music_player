// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

// Match the mono GS send path measured against SpessaSynth Core's DefaultGSDelay
// (4a6935c3, Apache-2.0). Keep filter states in Double and delay memory in Float.
struct GSSendFilter {
    var b0 = 1.0, b1 = 0.0, a1 = 0.0
    var x1 = 0.0, y1 = 0.0

    mutating func clear() {
        x1 = 0
        y1 = 0
    }

    mutating func process(_ x: Double) -> Double {
        // Preserve even very quiet sends exactly in bypass. Keep history for live edits.
        if b0 == 1 && b1 == 0 && a1 == 0 {
            x1 = x
            y1 = x
            return x
        }
        let y = b0 * x + b1 * x1 + a1 * y1
        x1 = x
        y1 = abs(y) < 1e-30 ? 0 : y
        return y1
    }

    mutating func setPreLowPass(_ value: UInt8, sampleRate: Double) {
        // Map the 32 kHz one-pole (B = value / 8) to the host rate.
        let scale = 32_000 / sampleRate
        let pole = Double(value) / 8
        let gain = (1 - pole) / (1 + pole)
        let t = gain * scale
        b0 = value == 0 ? 1 : gain * (1 + scale) / (1 + t)
        b1 = value == 0 ? 0 : gain * (scale - 1) / (1 + t)
        a1 = value == 0 ? 0 : (1 - t) / (1 + t)
    }
}

/// GS System Delay (CC94), independent of the CC91 reverb delay programs.
/// Configure off the render thread. Input is the summed, send-weighted stereo bus;
/// output includes Delay Level but no dry sound or downstream reverb.
final class GSSystemDelayUnit {
    private struct Preset {
        var ms: Double
        var feedback: Double  // signed GS units
        var leftRatio = 1.0  // in 24ths of the center time
        var rightRatio = 1.0
        var center = 127.0
        var left = 0.0
        var right = 0.0
        var toReverb: Float = 0
    }

    // SC-88Pro Owner's Manual pp. 54, 195 specifies the types and Delay 1 defaults.
    // All ten match SpessaSynth Core 4a6935c3 setDelayMacro (SC-8850 p. 85).
    // All start with Level 64 and Pre-LPF 0. Pan Repeat's 88/133% are 21/32 ticks.
    private static let presets: [Preset] = [
        .init(ms: 340, feedback: 16),
        .init(ms: 550, feedback: 16),
        .init(ms: 1000, feedback: 8),
        .init(ms: 130, feedback: 8),
        .init(
            ms: 500, feedback: 10, leftRatio: 12, rightRatio: 24, center: 0, left: 125, right: 60),
        .init(ms: 700, feedback: 7, leftRatio: 12, rightRatio: 24, center: 0, left: 125, right: 60),
        .init(
            ms: 1000, feedback: 9, leftRatio: 12, rightRatio: 24, center: 0, left: 120, right: 64),
        .init(ms: 260, feedback: 8, leftRatio: 12, rightRatio: 24, center: 0, left: 120, right: 64),
        .init(
            ms: 700, feedback: -3, leftRatio: 12, rightRatio: 24, center: 0, left: 114, right: 60,
            toReverb: 36),
        .init(
            ms: 750, feedback: -24, leftRatio: 21, rightRatio: 32, center: 97, left: 127, right: 67),
    ]

    private var ring: UnsafeMutableBufferPointer<Float>?
    private var sampleRate = 48_000.0
    private var head = 0
    private var validFrames = 0
    private var preset = presets[0]
    private var outputGain = 1.0
    private var presetReturnTrim: Float = 1
    private var dcBlocker = GSSendFilter()
    private var lowPass = GSSendFilter()
    private var centerFrames = 1
    private var leftFrames = 1
    private var rightFrames = 1
    private var feedback = 0.0
    private var previousCenter = 0.0

    private(set) var maxDelayFrames = 0
    var reverbSend: Float { preset.toReverb / 128 }
    /// Current frame's mono contribution to reverb, including send gain, before Delay Level.
    private(set) var reverbOutput: Float = 0

    deinit { ring?.deallocate() }

    func configure(sampleRate: Double) {
        precondition(sampleRate.isFinite && sampleRate > 0)
        self.sampleRate = sampleRate
        let t = tan(.pi * min(19.88, sampleRate * 0.49) / sampleRate)
        let b = 1 / (1 + t)
        dcBlocker = GSSendFilter(b0: b, b1: -b, a1: (1 - t) / (1 + t))
        maxDelayFrames = max(1, Int(sampleRate.rounded()))
        ring?.deallocate()
        ring = .allocate(capacity: maxDelayFrames)
        ring?.initialize(repeating: .zero)
        reset()
        setMacro(0)
    }

    /// Invalidate history in constant time, without changing any controls.
    func reset() {
        dcBlocker.clear()
        lowPass.clear()
        clearLine()
    }

    private func clearLine() {
        validFrames = 0
        head = 0
        previousCenter = 0
        reverbOutput = 0
    }

    func setMacro(_ macro: UInt8, soundCanvas: Bool = false) {
        guard Int(macro) < Self.presets.count else { return }
        var next = Self.presets[Int(macro)]
        // SC-88Pro GS preset tap times (ms), measured separately on L/R.
        // Preserve the center feedback clock. Explicit 53/54 writes win.
        if soundCanvas {
            switch macro {
            case 4: next.leftRatio = 24 * 250.5 / 500; next.rightRatio = 24 * 501 / 500
            case 5, 8: next.leftRatio = 24 * 346.5 / 700; next.rightRatio = 24 * 701.34 / 700
            case 6: next.leftRatio = 24 * 498.5 / 1000
            case 7: next.leftRatio = 24 * 130.5 / 260; next.rightRatio = 24 * 260.5 / 260
            case 9: next.leftRatio = 24 * 658.5 / 750
            default: break
            }
        }
        // Only attenuate the preset's reverb feed, not the delay itself.
        presetReturnTrim = soundCanvas && macro == 8 ? 0.25 : 1
        if preset.ms != next.ms { clearLine() }
        preset = next
        outputGain = 1
        lowPass.setPreLowPass(0, sampleRate: sampleRate)
        updateTaps()
    }

    /// Low address byte of 40 01 50–5A. Ignore out-of-range writes.
    func setParameter(_ address: UInt8, value: UInt8) {
        guard value <= 127 else { return }
        switch address {
        case 0x50: return setMacro(value)
        case 0x51 where value <= 7:
            lowPass.setPreLowPass(value, sampleRate: sampleRate)
            return
        case 0x52 where (1...0x73).contains(value):
            let ms = Self.milliseconds(value)
            if preset.ms != ms { clearLine() }
            preset.ms = ms
        case 0x53 where (1...0x78).contains(value): preset.leftRatio = Double(value)
        case 0x54 where (1...0x78).contains(value): preset.rightRatio = Double(value)
        case 0x55: preset.center = Double(value)
        case 0x56: preset.left = Double(value)
        case 0x57: preset.right = Double(value)
        case 0x58: outputGain = Double(value) / 64
        case 0x59: preset.feedback = Double(value) - 64
        case 0x5A:
            preset.toReverb = Float(value)
            presetReturnTrim = 1
        default: return
        }
        updateTaps()
    }

    // SC-88Pro p. 195: piecewise time codes, not a linear 0–1 s control.
    private static func milliseconds(_ code: UInt8) -> Double {
        let v = Double(code)
        switch code {
        case ..<0x14: return 0.1 + (v - 1) * 0.1
        case ..<0x23: return 2 + (v - 0x14) * 0.2
        case ...0x2D: return 5 + (v - 0x23) / 2
        case ...0x37: return 10 + (v - 0x2D)
        case ...0x46: return 20 + (v - 0x37) * 2
        case ...0x50: return 50 + (v - 0x46) * 5
        case ...0x5A: return 100 + (v - 0x50) * 10
        case ...0x69: return 200 + (v - 0x5A) * 20
        default: return 500 + (v - 0x69) * 50
        }
    }

    private func updateTaps() {
        let framesPerMs = sampleRate / 1000
        func frames(_ ratio: Double) -> Int {
            let ms = min(1000, preset.ms * (ratio * (1.0 / 24)))
            return max(1, Int((ms * framesPerMs).rounded()))
        }
        centerFrames = frames(24)
        leftFrames = frames(preset.leftRatio)
        rightFrames = frames(preset.rightRatio)
        feedback = preset.feedback * (124.0 / 8192)
    }

    func process(left: Float, right: Float) -> (left: Float, right: Float) {
        guard let ring else { return (0, 0) }
        // Only the post-pan stereo bus is available here. Fold it to one mono GS send.
        let input = lowPass.process(dcBlocker.process(Double((left + right) * 0.5)))
        // Read before overwriting the one-second tap. Feedback uses the previous
        // frame's unscaled center, even when the center return is muted.
        let center = tap(ring, centerFrames)
        let l = tap(ring, leftFrames) * (preset.left / 128)
        let r = tap(ring, rightFrames) * (preset.right / 128)
        let c = center * (preset.center / 128)
        let sample = Float(input + previousCenter * feedback)
        ring[head] = abs(sample) < Float.leastNormalMagnitude ? 0 : sample
        previousCenter = center
        head += 1
        if head == ring.count { head = 0 }
        if validFrames < ring.count { validFrames += 1 }
        reverbOutput = Float((l + r + c) * Double(reverbSend)) * presetReturnTrim
        return (Float((l + c) * outputGain), Float((r + c) * outputGain))
    }

    private func tap(_ ring: UnsafeMutableBufferPointer<Float>, _ delay: Int) -> Double {
        guard delay <= validFrames else { return 0 }
        let i = head - delay
        return Double(ring[i < 0 ? i + ring.count : i])
    }
}
